import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const runMock = vi.hoisted(() => vi.fn());
const safeRunMock = vi.hoisted(() => vi.fn());
vi.mock('../src/main/process', async importOriginal => ({
  ...await importOriginal<typeof import('../src/main/process')>(),
  run: runMock,
  safeRun: safeRunMock,
}));

import { GithubService } from '../src/main/github';
import { Store } from '../src/main/store';

let root: string;
let homeDir: string;
let store: Store;

beforeEach(() => {
  root = fs.mkdtempSync(path.join(os.tmpdir(), 'aiguard-github-'));
  homeDir = fs.mkdtempSync(path.join(os.tmpdir(), 'aiguard-home-'));
  vi.spyOn(os, 'homedir').mockReturnValue(homeDir);
  store = new Store(root);
  runMock.mockReset().mockResolvedValue({ code: 0, stdout: '', stderr: '' });
  safeRunMock.mockReset().mockImplementation(async (_cmd: string, args: string[]) => ({
    code: 0, stderr: '',
    stdout: args.includes('--get') ? (args.at(-1) === 'http.proxy' ? 'http://127.0.0.1:15236' : '') : '',
  }));
});

afterEach(() => {
  vi.restoreAllMocks();
  fs.rmSync(root, { recursive: true, force: true });
  fs.rmSync(homeDir, { recursive: true, force: true });
});

describe('GitHub 代理静默同步', () => {
  it('代理切换只同步 git 代理与 SSH ProxyCommand 地址，不执行网络认证测试', async () => {
    store.writeJson('github-backup.json', { active: true });
    fs.mkdirSync(path.join(homeDir, '.ssh'), { recursive: true });
    fs.writeFileSync(path.join(homeDir, '.ssh', 'config'), '# >>> AI Desktop Guard >>>\nHost github.com\n  ProxyCommand "C:/Git/connect.exe" -H 127.0.0.1:15236 %h %p\n# <<< AI Desktop Guard <<<\n');
    const service = new GithubService(store, () => 'http://127.0.0.1:15236');
    await service.syncProxy('http://127.0.0.1:7897');
    const ssh = fs.readFileSync(path.join(homeDir, '.ssh', 'config'), 'utf8');
    expect(ssh).toContain('-H 127.0.0.1:7897 %h %p');
    expect(runMock.mock.calls.every(call => !(call[1] as string[]).includes('ls-remote'))).toBe(true);
    expect(safeRunMock.mock.calls.every(call => call[0] !== 'ssh')).toBe(true);
  });
});
