import AVFoundation
import Capacitor
import XCTest
@testable import NativeAudioPlugin

final class PluginTests: XCTestCase {

    private var plugin = NativeAudio()
    private let fixtureDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var tempFileURL: URL { fixtureDirectory.appendingPathComponent("audio.wav") }
    private let testAssetId = "testAssetId"
    private let testRemoteAssetId = "testRemoteAssetId"

    override func setUpWithError() throws {
        try super.setUpWithError()
        plugin = NativeAudio()
        plugin.isRunningTests = true
        plugin.bindAudioQueueForUnitTests()

        try FileManager.default.createDirectory(at: fixtureDirectory, withIntermediateDirectories: true)
        try createTestAudioFile(at: tempFileURL)
    }

    override func tearDownWithError() throws {
        plugin.audioQueue.sync(flags: .barrier) {
            for case let asset as AudioAsset in plugin.audioList.values {
                asset.onComplete = nil
                asset.unload()
            }
            plugin.audioList.removeAll()
            plugin.playOnceAssets.removeAll()
            plugin.notificationMetadataMap.removeAll()
        }
        // Drain callbacks queued by unload before removing files or starting another test.
        plugin.audioQueue.sync(flags: .barrier) {}
        if FileManager.default.fileExists(atPath: fixtureDirectory.path) {
            try FileManager.default.removeItem(at: fixtureDirectory)
        }
        try super.tearDownWithError()
    }

    private func createTestAudioFile(at url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let frameCount: AVAudioFrameCount = 80_000
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let samples = try XCTUnwrap(buffer.floatChannelData?.pointee)
        samples.initialize(repeating: 0, count: Int(frameCount))

        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 8_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        try file.write(from: buffer)
    }

    private func makeAsset(volume: Float = 1) -> AudioAsset {
        plugin.audioQueue.sync(flags: .barrier) {
            let asset = AudioAsset(
                owner: plugin,
                withAssetId: testAssetId,
                withPath: tempFileURL.path,
                withChannels: 1,
                withVolume: volume
            )
            plugin.audioList[testAssetId] = asset
            return asset
        }
    }

    private func makeRemoteAsset() -> RemoteAudioAsset {
        plugin.audioQueue.sync(flags: .barrier) {
            // Exercise AVPlayer with the local WAV fixture so tests do not depend on a public server.
            let asset = RemoteAudioAsset(
                owner: plugin,
                withAssetId: testRemoteAssetId,
                withPath: tempFileURL.absoluteString,
                withChannels: 1,
                withVolume: 0.6,
                withHeaders: nil
            )
            plugin.audioList[testRemoteAssetId] = asset
            return asset
        }
    }

    private func invoke(
        _ methodName: String,
        options: [String: Any],
        perform: (CAPPluginCall) -> Void
    ) throws -> PluginCallResultData {
        let completed = expectation(description: "\(methodName) callback")
        var response: PluginCallResultData?
        var failureMessage: String?
        // Match the bridge conversion, including nested notification metadata.
        let bridgedOptions = try XCTUnwrap(JSTypes.coerceDictionaryToJSObject(options))
        let call = try XCTUnwrap(CAPPluginCall(
            callbackId: UUID().uuidString,
            methodName: methodName,
            options: bridgedOptions,
            success: { result, _ in
                response = result?.data ?? [:]
                completed.fulfill()
            },
            error: { error in
                failureMessage = error?.message ?? "Plugin rejected the call"
                completed.fulfill()
            }
        ))
        perform(call)
        wait(for: [completed], timeout: 5)
        if let failureMessage {
            throw NSError(domain: "PluginTests.PluginCall", code: 1, userInfo: [NSLocalizedDescriptionKey: failureMessage])
        }
        return try XCTUnwrap(response)
    }

    private func playOnce(options: [String: Any] = [:]) throws -> String {
        var mergedOptions: [String: Any] = [
            "assetPath": tempFileURL.absoluteString,
            "isUrl": true,
            "autoPlay": false
        ]
        mergedOptions.merge(options) { _, value in value }
        let response = try invoke("playOnce", options: mergedOptions, perform: plugin.playOnce)
        return try XCTUnwrap(response["assetId"] as? String)
    }

    private func finishPlayback(assetId: String) throws {
        let asset = try XCTUnwrap(plugin.readOnAudioQueue { plugin.audioList[assetId] as? AudioAsset })
        let player = try XCTUnwrap(plugin.readOnAudioQueue { asset.channels.first })
        plugin.audioQueue.sync(flags: .barrier) {
            asset.audioPlayerDidFinishPlaying(player, successfully: true)
        }
        plugin.audioQueue.sync(flags: .barrier) {}
    }

    private func waitForAudioState(_ description: String, condition: @escaping () -> Bool) {
        let predicate = NSPredicate { [self] _, _ in plugin.readOnAudioQueue(condition) }
        let reachedState = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        reachedState.expectationDescription = description
        wait(for: [reachedState], timeout: 5)
    }
}

extension PluginTests {

    func testAudioAssetInitialization() {
        let asset = makeAsset(volume: 0.5)
        plugin.readOnAudioQueue {
            XCTAssertEqual(asset.assetId, testAssetId)
            XCTAssertEqual(asset.initialVolume, 0.5)
            XCTAssertEqual(asset.channels.count, 1)
            XCTAssertEqual(asset.channels.first?.duration ?? 0, 10, accuracy: 0.01)
        }
    }

    func testAudioAssetVolumeControl() throws {
        let asset = makeAsset()
        let player = try XCTUnwrap(plugin.readOnAudioQueue { asset.channels.first })
        plugin.audioQueue.sync(flags: .barrier) {
            asset.setVolume(volume: 0.7, fadeDuration: 0)
            XCTAssertEqual(player.volume, 0.7, accuracy: 0.001)
        }
    }

    func testAudioAssetLocalFileURLs() throws {
        let fileURL = fixtureDirectory.appendingPathComponent("audio space #%.wav")
        try FileManager.default.copyItem(at: tempFileURL, to: fileURL)
        for path in [fileURL.path, fileURL.absoluteString] {
            for legacyInitializer in [false, true] {
                plugin.audioQueue.sync(flags: .barrier) {
                    let asset: AudioAsset
                    if legacyInitializer {
                        asset = AudioAsset(
                            owner: plugin, withAssetId: testAssetId, withPath: path,
                            withChannels: 1, withVolume: 1, withFadeDelay: nil
                        )
                    } else {
                        asset = AudioAsset(
                            owner: plugin, withAssetId: testAssetId, withPath: path,
                            withChannels: 1, withVolume: 1
                        )
                    }
                    XCTAssertEqual(asset.channels.count, 1, path)
                    XCTAssertEqual(asset.channels.first?.url?.isFileURL, true, path)
                    XCTAssertEqual(asset.channels.first?.url?.standardizedFileURL, fileURL.standardizedFileURL, path)
                    asset.unload()
                }
            }
        }
    }

    func testRemoteAudioAssetInitialization() {
        let asset = makeRemoteAsset()
        plugin.readOnAudioQueue {
            XCTAssertEqual(asset.assetId, testRemoteAssetId)
            XCTAssertEqual(asset.initialVolume, 0.6)
            XCTAssertEqual(asset.asset?.url, tempFileURL)
            XCTAssertEqual(asset.players.count, 1)
        }
    }

    func testPluginPreloadMethod() throws {
        _ = try invoke("preload", options: [
            "assetId": testAssetId,
            "assetPath": tempFileURL.absoluteString,
            "volume": 0.8,
            "channels": 2
        ], perform: plugin.preload)

        let asset = try XCTUnwrap(plugin.readOnAudioQueue { plugin.audioList[testAssetId] as? AudioAsset })
        plugin.readOnAudioQueue {
            XCTAssertEqual(asset.assetId, testAssetId)
            XCTAssertEqual(asset.initialVolume, 0.8)
            XCTAssertEqual(asset.channels.count, 2)
        }
    }

    func testFadeEffects() throws {
        let assetId = try playOnce(options: ["autoPlay": true])
        let asset = try XCTUnwrap(plugin.readOnAudioQueue { plugin.audioList[assetId] as? AudioAsset })
        let player = try XCTUnwrap(plugin.readOnAudioQueue { asset.channels.first })

        plugin.audioQueue.sync(flags: .barrier) {
            asset.playWithFade(time: 0, volume: 0.8, fadeInDuration: 0.24)
        }
        waitForAudioState("Fade-in reaches target volume") {
            player.isPlaying && abs(player.volume - 0.8) < 0.01
        }
        plugin.audioQueue.sync(flags: .barrier) {
            asset.stopWithFade(fadeOutDuration: 0.24)
        }
        waitForAudioState("Fade-out stops playback") {
            !player.isPlaying && player.volume < 0.01 && asset.dispatchedCompleteMap[assetId] == true
        }
    }

    func testClearCache() throws {
        let cache = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let audioFile = cache.appendingPathComponent("\(UUID().uuidString).wav")
        let otherFile = cache.appendingPathComponent("\(UUID().uuidString).txt")
        defer {
            try? FileManager.default.removeItem(at: audioFile)
            try? FileManager.default.removeItem(at: otherFile)
        }
        try Data([1]).write(to: audioFile)
        try Data([2]).write(to: otherFile)

        RemoteAudioAsset.clearCache()

        XCTAssertFalse(FileManager.default.fileExists(atPath: audioFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherFile.path))
    }

    func testNotificationObserverPattern() {
        let asset = makeRemoteAsset()
        plugin.audioQueue.sync(flags: .barrier) {
            XCTAssertTrue(asset.notificationObservers.isEmpty)
            asset.resume()
            XCTAssertEqual(asset.notificationObservers.count, 1)
            asset.cleanupNotificationObservers()
            XCTAssertTrue(asset.notificationObservers.isEmpty)
        }
    }

    func testFadeCancellation() throws {
        let assetId = try playOnce(options: ["autoPlay": true])
        let asset = try XCTUnwrap(plugin.readOnAudioQueue { plugin.audioList[assetId] as? AudioAsset })
        let player = try XCTUnwrap(plugin.readOnAudioQueue { asset.channels.first })
        let task = plugin.audioQueue.sync(flags: .barrier) { () -> DispatchWorkItem? in
            asset.fadeOut(audio: player, fadeOutDuration: 0.24, toPause: true)
            return asset.fadeTask
        }
        let fadeTask = try XCTUnwrap(task)
        plugin.audioQueue.sync(flags: .barrier) {
            asset.setVolume(volume: 0.6, fadeDuration: 0)
            XCTAssertTrue(fadeTask.isCancelled)
            XCTAssertNil(asset.fadeTask)
        }

        let settled = expectation(description: "Cancelled fade cannot pause playback later")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            plugin.readOnAudioQueue {
                XCTAssertTrue(player.isPlaying)
                XCTAssertEqual(player.volume, 0.6, accuracy: 0.001)
            }
            settled.fulfill()
        }
        wait(for: [settled], timeout: 5)
    }
}

extension PluginTests {

    func testPlayOnceWithAutoPlay() throws {
        let assetId = try playOnce(options: ["autoPlay": true])
        let asset = try XCTUnwrap(plugin.readOnAudioQueue { plugin.audioList[assetId] as? AudioAsset })
        plugin.readOnAudioQueue {
            XCTAssertTrue(assetId.hasPrefix("playOnce_"))
            XCTAssertTrue(plugin.playOnceAssets.contains(assetId))
            XCTAssertEqual(asset.channels.count, 1)
            XCTAssertTrue(asset.isPlaying())
        }
    }

    func testPlayOnceWithoutAutoPlay() throws {
        let assetId = try playOnce(options: ["volume": 0.8])
        let asset = try XCTUnwrap(plugin.readOnAudioQueue { plugin.audioList[assetId] as? AudioAsset })
        plugin.readOnAudioQueue {
            XCTAssertTrue(plugin.playOnceAssets.contains(assetId))
            XCTAssertEqual(asset.channels.count, 1)
            XCTAssertEqual(asset.initialVolume, 0.8)
            XCTAssertFalse(asset.isPlaying())
        }
    }

    func testPlayOnceCleanupAfterCompletion() throws {
        let assetId = try playOnce(options: ["notificationMetadata": ["title": "Test Song"]])
        try finishPlayback(assetId: assetId)

        plugin.readOnAudioQueue {
            XCTAssertNil(plugin.audioList[assetId])
            XCTAssertFalse(plugin.playOnceAssets.contains(assetId))
            XCTAssertNil(plugin.notificationMetadataMap[assetId])
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempFileURL.path))
    }

    func testPlayOnceWithDeleteAfterPlay() throws {
        let deletableURL = fixtureDirectory.appendingPathComponent("deletable.wav")
        try FileManager.default.copyItem(at: tempFileURL, to: deletableURL)
        let assetId = try playOnce(options: [
            "assetPath": deletableURL.absoluteString,
            "autoPlay": true,
            "deleteAfterPlay": true
        ])
        XCTAssertTrue(FileManager.default.fileExists(atPath: deletableURL.path))
        try finishPlayback(assetId: assetId)

        XCTAssertFalse(FileManager.default.fileExists(atPath: deletableURL.path))
        plugin.readOnAudioQueue {
            XCTAssertNil(plugin.audioList[assetId])
            XCTAssertFalse(plugin.playOnceAssets.contains(assetId))
        }
    }

    func testPlayOnceWithNotificationMetadata() throws {
        let metadata = [
            "title": "Test Song",
            "artist": "Test Artist",
            "album": "Test Album",
            "artworkUrl": "https://example.com/artwork.jpg"
        ]
        let assetId = try playOnce(options: ["notificationMetadata": metadata])
        plugin.readOnAudioQueue {
            XCTAssertEqual(plugin.notificationMetadataMap[assetId], metadata)
        }
    }

    func testPlayOnceErrorHandlingAndCleanup() throws {
        let missingURL = fixtureDirectory.appendingPathComponent("missing.wav")
        XCTAssertThrowsError(try playOnce(options: [
            "assetPath": missingURL.absoluteString,
            "notificationMetadata": ["title": "Failed asset"]
        ])) { error in
            XCTAssertTrue(error.localizedDescription.contains("missing.wav"))
        }

        plugin.readOnAudioQueue {
            XCTAssertTrue(plugin.audioList.isEmpty)
            XCTAssertTrue(plugin.playOnceAssets.isEmpty)
            XCTAssertTrue(plugin.notificationMetadataMap.isEmpty)
        }
    }

    func testPlayOnceReturnsUniqueAssetId() throws {
        let first = try playOnce()
        let second = try playOnce()

        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.hasPrefix("playOnce_"))
        XCTAssertTrue(second.hasPrefix("playOnce_"))
        plugin.readOnAudioQueue {
            XCTAssertEqual(plugin.playOnceAssets, Set([first, second]))
            XCTAssertNotNil(plugin.audioList[first])
            XCTAssertNotNil(plugin.audioList[second])
        }
    }
}
