import { spawn, spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';
import path from 'node:path';
import fs from 'node:fs';

const root = process.cwd();
const tempHome = path.join(root, '.tmpdata', 'dev');
fs.mkdirSync(tempHome, { recursive: true });
const env = { ...process.env, AIGUARD_HOME: process.env.AIGUARD_HOME ?? tempHome, AIGUARD_RESOURCE_DIR: root };
const compiled = spawnSync(process.execPath, ['scripts/build-main.mjs'], { cwd: root, env, stdio: 'inherit' });
if (compiled.status !== 0) process.exit(compiled.status ?? 1);
const vite = spawn(process.execPath, ['node_modules/vite/bin/vite.js', '--host', '127.0.0.1'], { cwd: root, env, stdio: 'inherit' });
let electron;
const stop = () => { clearTimeout(start); vite.kill(); electron?.kill(); };
const start = setTimeout(() => {
  const binary = createRequire(import.meta.url)('electron');
  electron = spawn(binary, ['.'], { cwd: root, env: { ...env, VITE_DEV_SERVER_URL: 'http://127.0.0.1:5173' }, stdio: 'inherit' });
  electron.on('exit', () => { vite.kill(); process.exit(0); });
}, 1200);
process.on('SIGINT', () => { stop(); process.exit(0); });
vite.on('exit', code => { stop(); process.exit(code ?? 0); });
