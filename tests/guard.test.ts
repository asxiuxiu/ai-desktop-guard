import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { AppKey } from '../src/shared/types';

const curlMock = vi.hoisted(() => vi.fn());
const testTcpMock = vi.hoisted(() => vi.fn());
vi.mock('../src/main/process', async importOriginal => ({
  ...await importOriginal<typeof import('../src/main/process')>(),
  curl: curlMock,
  testTcp: testTcpMock,
}));

import { ConnectionGuardService } from '../src/main/guard';
import { Store } from '../src/main/store';
import type { PlatformAdapter } from '../src/main/platform';

const startedAt = new Date('2026-12-19T12:00:00Z');
let root: string;
let store: Store;
let guard: ConnectionGuardService;
let closeApp: ReturnType<typeof vi.fn>;

async function at(offsetMs: number): Promise<void> {
  vi.setSystemTime(startedAt.getTime() + offsetMs);
  await guard.tick();
}

beforeEach(() => {
  vi.useFakeTimers({ now: startedAt });
  curlMock.mockReset();
  testTcpMock.mockReset();
  testTcpMock.mockResolvedValue(true);
  root = fs.mkdtempSync(path.join(os.tmpdir(), 'aiguard-guard-'));
  store = new Store(root);
  closeApp = vi.fn().mockResolvedValue(undefined);
  const platform = {
    getProcesses: vi.fn(async (key: AppKey) => key === 'codex' ? [{ pid: 42, command: 'ChatGPT.exe --proxy-server=http://127.0.0.1:15236' }] : []),
    closeApp,
  } as unknown as PlatformAdapter;
  guard = new ConnectionGuardService(store, platform);
});

afterEach(() => {
  vi.useRealTimers();
  fs.rmSync(root, { recursive: true, force: true });
});

describe('应用实际链路监测', () => {
  it('正常时只请求 Codex 主地址，且五分钟内不重复探测', async () => {
    curlMock.mockResolvedValue('ok');
    await at(0);
    await at(1000);
    expect(curlMock.mock.calls.map(call => call[0])).toEqual(['https://chatgpt.com/cdn-cgi/trace']);
    expect(closeApp).not.toHaveBeenCalled();
    await at(300000);
    expect(curlMock).toHaveBeenCalledTimes(2);
    expect(curlMock.mock.calls.flat().join(' ')).not.toContain('gstatic');
  });

  it('主地址失败才尝试备用地址，任一成功就不记录故障', async () => {
    curlMock.mockImplementation(async (url: string) => {
      if (url.includes('chatgpt.com')) throw new Error('primary unavailable');
      return 'authorized response not required';
    });
    await at(0);
    expect(curlMock.mock.calls.map(call => call[0])).toEqual([
      'https://chatgpt.com/cdn-cgi/trace',
      'https://api.openai.com/v1/models',
    ]);
    expect(store.getLogs().filter(entry => entry.action === 'connection-guard-outage')).toHaveLength(0);
    expect(closeApp).not.toHaveBeenCalled();
  });

  it('持续不可达只记录一次故障，始终保留应用进程', async () => {
    curlMock.mockRejectedValue(new Error('offline'));
    await at(0);
    await at(300000);
    await at(3600000);
    const logs = store.getLogs();
    expect(logs.filter(entry => entry.action === 'connection-guard-outage')).toHaveLength(1);
    expect(logs.filter(entry => entry.action === 'connection-guard-cut')).toHaveLength(0);
    expect(closeApp).not.toHaveBeenCalled();
    expect(store.readJson<{ detail: string }>('connection-guard.json', { detail: '' }).detail).toContain('保留进程等待重连');
  });

  it('恢复时记录一次恢复事件并清除故障计时', async () => {
    curlMock.mockRejectedValue(new Error('offline'));
    await at(0);
    curlMock.mockResolvedValue('ok');
    await at(300000);
    await at(600000);
    const logs = store.getLogs();
    expect(logs.filter(entry => entry.action === 'connection-guard-outage')).toHaveLength(1);
    expect(logs.filter(entry => entry.action === 'connection-guard-recovered')).toHaveLength(1);
    expect(logs.find(entry => entry.action === 'connection-guard-recovered')?.detail.durationMs).toBe(300000);
    expect(closeApp).not.toHaveBeenCalled();
  });

  it('代理端口持续不可达时不请求业务地址，也不关闭应用', async () => {
    testTcpMock.mockResolvedValue(false);
    await at(0);
    await at(3600000);
    expect(curlMock).not.toHaveBeenCalled();
    expect(store.getLogs().filter(entry => entry.action === 'connection-guard-outage')).toHaveLength(1);
    expect(closeApp).not.toHaveBeenCalled();
  });
});
