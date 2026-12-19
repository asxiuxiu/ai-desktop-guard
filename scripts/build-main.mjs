import { build } from 'esbuild';
import { spawnSync } from 'node:child_process';

await Promise.all([
  build({ entryPoints: ['src/main/main.ts'], bundle: true, platform: 'node', target: 'node20', format: 'cjs', outfile: 'dist/main/main.cjs', external: ['electron'], sourcemap: true }),
  build({ entryPoints: ['src/main/preload.ts'], bundle: true, platform: 'node', target: 'node20', format: 'cjs', outfile: 'dist/main/preload.cjs', external: ['electron'], sourcemap: true }),
  build({ entryPoints: ['src/main/background.ts'], bundle: true, platform: 'node', target: 'node20', format: 'cjs', outfile: 'dist/main/background.cjs', external: ['electron'], sourcemap: true }),
]);
const result = spawnSync(process.execPath, ['node_modules/typescript/bin/tsc', '--noEmit'], { stdio: 'inherit' });
if (result.status !== 0) process.exit(result.status ?? 1);
