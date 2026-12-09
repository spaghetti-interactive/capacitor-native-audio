import { spawnSync } from 'node:child_process';
import { cpSync, existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const deadline = Date.now() + 600000;
const outputs = ['dist/esm/index.js', 'scripts/configure-dependencies.mjs'];

function run(args, cwd = root) {
  const remaining = deadline - Date.now();
  if (remaining <= 0) throw new Error('Git prepare exceeded its 10 minute deadline');
  const result = spawnSync('bun', args, {
    cwd,
    stdio: 'inherit',
    timeout: remaining,
    killSignal: 'SIGKILL',
  });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`bun ${args.join(' ')} failed (${result.status ?? result.signal})`);
}

if (existsSync(join(root, 'src/index.ts'))) {
  // Bun does not install a Git dependency's devDependencies before running prepare.
  const buildDependencies = ['typescript', '@capacitor/docgen', 'rimraf', '@types/node', '@capacitor/core'];
  if (buildDependencies.some((name) => !existsSync(join(root, 'node_modules', name, 'package.json')))) {
    console.log('Building Git dependency with isolated, locked build dependencies');
    const workspace = mkdtempSync(join(tmpdir(), 'native-audio-prepare-'));
    try {
      for (const input of ['package.json', 'bun.lock', 'tsconfig.json', 'README.md', 'src', 'scripts']) {
        cpSync(join(root, input), join(workspace, input), { recursive: true });
      }
      // Suppress prepare during the build-only install to avoid recursion.
      run(['install', '--frozen-lockfile', '--ignore-scripts'], workspace);
      run(['run', 'build'], workspace);
      // Keep build tools and duplicate Capacitor peers out of the consuming app.
      rmSync(join(root, 'dist'), { recursive: true, force: true });
      cpSync(join(workspace, 'dist'), join(root, 'dist'), { recursive: true });
      cpSync(join(workspace, 'scripts/configure-dependencies.mjs'), join(root, 'scripts/configure-dependencies.mjs'));
    } finally {
      rmSync(workspace, { recursive: true, force: true });
    }
  } else {
    run(['run', 'build']);
  }
}

for (const output of outputs) {
  if (!existsSync(join(root, output))) throw new Error(`Git prepare did not produce ${output}`);
}
