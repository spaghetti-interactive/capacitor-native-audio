package ee.forgr.audio;

import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotSame;
import static org.junit.Assert.assertTrue;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.doAnswer;
import static org.mockito.Mockito.mock;

import android.content.res.AssetFileDescriptor;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import com.getcapacitor.PluginCall;
import java.io.File;
import java.io.FileDescriptor;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Consumer;
import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.annotation.Config;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 28)
public class ForkRegressionUnitTest {

    @Rule
    public TemporaryFolder temporaryFolder = new TemporaryFolder();

    @Test
    public void preload_processesRequestsOffMainThread() throws Exception {
        NativeAudio plugin = new NativeAudio();
        assertProcessesRequestOffMainThread(plugin::preload);
    }

    @Test
    public void playOnce_processesRequestsOffMainThread() throws Exception {
        NativeAudio plugin = new NativeAudio();
        assertProcessesRequestOffMainThread(plugin::playOnce);
    }

    @Test
    public void close_releasesOwnedFileDescriptorAndCanBeRepeated() throws Exception {
        File file = temporaryFolder.newFile("audio.wav");
        try (
            AssetFileDescriptor descriptor = new AssetFileDescriptor(
                ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY),
                0,
                AssetFileDescriptor.UNKNOWN_LENGTH
            );
            AudioAsset asset = new AudioAsset(new NativeAudio(), "owned-descriptor", descriptor, 0, 1.0f)
        ) {
            FileDescriptor ownedDescriptor = descriptor.getFileDescriptor();
            assertTrue(ownedDescriptor.valid());
            asset.close();
            assertFalse(ownedDescriptor.valid());
            asset.close();
        }
    }

    private void assertProcessesRequestOffMainThread(Consumer<PluginCall> operation) throws Exception {
        PluginCall call = mock(PluginCall.class);
        CountDownLatch completed = new CountDownLatch(1);
        AtomicReference<Thread> worker = new AtomicReference<>();
        doAnswer((invocation) -> {
            worker.set(Thread.currentThread());
            completed.countDown();
            return null;
        })
            .when(call)
            .reject(anyString());

        // Missing options exercise request handling without preparing an actual media player.
        operation.accept(call);

        assertTrue("The request must finish without waiting for the main looper", completed.await(5, TimeUnit.SECONDS));
        assertNotSame("Request handling must not block the UI thread", Looper.getMainLooper().getThread(), worker.get());
    }
}
