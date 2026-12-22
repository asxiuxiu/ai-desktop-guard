import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const testTcpMock = vi.hoisted(() => vi.fn());
const safeRunMock = vi.hoisted(() => vi.fn());
const firstIpMock = vi.hoisted(() => vi.fn());
const rescueMock = vi.hoisted(() => vi.fn());
vi.mock('../src/main/process', async importOriginal => ({
  ...await importOriginal<typeof import('../src/main/process')>(),
  testTcp: testTcpMock,
  safeRun: safeRunMock,
}));
vi.mock('../src/main/probe', () => ({ firstIp: firstIpMock }));
vi.mock('../src/main/clash', () => ({ ClashRescue: class { rescue = rescueMock; } }));

import { FailoverService } from '../src/main/failover';
import { Store } from '../src/main/store';
import type { PlatformAdapter } from '../src/main/platform';

const current = 'http://127.0.0.1:15236';
const alternate = 'http://127.0.0.1:7897';
let root: string;
let store: Store;
let platform: PlatformAdapter;
let applyProxy: ReturnType<typeof vi.fn>;

beforeEach(() => {
  testTcpMock.mockReset();
  safeRunMock.mockReset();
  firstIpMock.mockReset();
  rescueMock.mockReset();
  safeRunMock.mockResolvedValue({ code: 0, stdout: '', stderr: '' });
  root = fs.mkdtempSync(path.join(os.tmpdir(), 'aiguard-failover-'));
  store = new Store(root);
  const config = store.getConfig();
  config.failover.enabled = true;
  config.failover.autoSwitch = false;
  config.failover.extraCandidates = [alternate];
  store.saveConfig(config);
  store.writeJson('proxy-failover.json', { mode: 'proxy', activeUrl: current, activeTool: 'Veee', failOpen: false });
  applyProxy = vi.fn().mockResolvedValue(undefined);
  platform = {
    getProxySettings: vi.fn().mockResolvedValue({ proxyEnabled: true, proxyServer: '127.0.0.1:15236', autoConfigUrl: '', bypass: [], env: {} }),
    applyProxy,
    restoreProxy: vi.fn().mockResolvedValue(undefined),
    setUserProxy: vi.fn().mockResolvedValue(undefined),
  } as unknown as PlatformAdapter;
});

afterEach(() => {
  fs.rmSync(root, { recursive: true, force: true });
});

describe('代理巡检保持当前出口', () => {
  it('自动切换关闭时，当前代理不可用也保持原地址且不进行节点救援', async () => {
    testTcpMock.mockResolvedValue(false);
    const result = await new FailoverService(store, platform).ensure('scheduled');
    expect(result).toMatchObject({ mode: 'proxy', activeUrl: current, autoSwitch: false, failOpen: false });
    expect(result.reason).toContain('保持现有代理并等待恢复');
    expect(applyProxy).not.toHaveBeenCalled();
    expect(rescueMock).not.toHaveBeenCalled();
  });

  it('手动巡检可以显式选择验证通过的备用代理', async () => {
    testTcpMock.mockImplementation(async (_host: string, port: number) => port === 7897);
    firstIpMock.mockResolvedValue({ country: 'US', region: 'California', timezone: 'America/Los_Angeles' });
    const result = await new FailoverService(store, platform).ensure('manual');
    expect(result).toMatchObject({ mode: 'proxy', activeUrl: alternate, failOpen: false });
    expect(applyProxy).toHaveBeenCalledWith(alternate, null, expect.any(Array));
  });

  it('不同来源标签的同一代理地址只探测一次', async () => {
    safeRunMock.mockImplementation(async (command: string) => command === 'netstat.exe'
      ? { code: 0, stdout: '  TCP    127.0.0.1:15236          0.0.0.0:0              LISTENING       1234', stderr: '' }
      : { code: 0, stdout: '', stderr: '' });
    (platform.getProxySettings as ReturnType<typeof vi.fn>).mockResolvedValue({ proxyEnabled: true, proxyServer: '127.0.0.1:15236', autoConfigUrl: '', bypass: [], env: { HTTP_PROXY: current } });
    testTcpMock.mockResolvedValue(true);
    firstIpMock.mockResolvedValue({ country: 'US', region: 'California', timezone: 'America/Los_Angeles' });
    const result = await new FailoverService(store, platform).ensure('scheduled');
    expect(result.candidates.filter(item => item.url === current)).toHaveLength(1);
    expect(result.candidates.find(item => item.url === current)?.tool).toBe('Veee');
  });

  it('启动时若代理与用户环境变量已生效则跳过重复应用，未生效时才应用', async () => {
    const relay = 'http://127.0.0.1:15239';
    (platform.getProxySettings as ReturnType<typeof vi.fn>).mockResolvedValue({
      proxyEnabled: true, proxyServer: '127.0.0.1:15236', autoConfigUrl: '', bypass: [],
      env: { HTTP_PROXY: relay, HTTPS_PROXY: relay, http_proxy: relay, https_proxy: relay },
    });
    testTcpMock.mockResolvedValue(true);
    firstIpMock.mockResolvedValue({ country: 'US', region: 'California', timezone: 'America/Los_Angeles' });
    await new FailoverService(store, platform).ensure('launch');
    expect(applyProxy).not.toHaveBeenCalled();
    expect(platform.setUserProxy).not.toHaveBeenCalled();

    (platform.getProxySettings as ReturnType<typeof vi.fn>).mockResolvedValue({
      proxyEnabled: false, proxyServer: '127.0.0.1:15236', autoConfigUrl: '', bypass: [], env: {},
    });
    await new FailoverService(store, platform).ensure('launch');
    expect(applyProxy).toHaveBeenCalledTimes(1);
  });
});
