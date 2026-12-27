import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const probeEnvironmentMock = vi.hoisted(() => vi.fn());
const testTcpMock = vi.hoisted(() => vi.fn());
vi.mock('../src/main/probe', () => ({ probeEnvironment: probeEnvironmentMock }));
vi.mock('../src/main/process', async importOriginal => ({
  ...await importOriginal<typeof import('../src/main/process')>(),
  testTcp: testTcpMock,
}));

import { GuardService } from '../src/main/service';
import { Store } from '../src/main/store';
import type { PlatformAdapter } from '../src/main/platform';

const probeResult = {
  proxyOk: true, proxyUrl: 'http://127.0.0.1:7897',
  ip: { ip: '203.0.113.42', country: 'US', countryName: 'United States', region: 'California', city: 'Los Angeles', timezone: 'America/Los_Angeles', org: 'Test', source: 'fixture' },
  fraud: { score: 1, hosting: false, proxyFlag: false, isp: 'Test' }, dns: null, skew: 0, direct: null, cached: false,
};

let root: string;
let store: Store;
let platform: PlatformAdapter;

beforeEach(() => {
  probeEnvironmentMock.mockReset();
  probeEnvironmentMock.mockResolvedValue(probeResult);
  testTcpMock.mockReset().mockResolvedValue(true);
  root = fs.mkdtempSync(path.join(os.tmpdir(), 'aiguard-service-'));
  store = new Store(root);
  platform = {
    getSystemStatus: vi.fn().mockResolvedValue({ timezone: 'Pacific Standard Time', culture: 'en-US', geoId: 244, expectedTimezone: 'Pacific Standard Time', expectedCulture: 'en-US', expectedGeoId: 244, autoTimezone: false }),
    getLockStatus: vi.fn().mockResolvedValue({ mode: 'firewall', enabled: false, rules: 0, detail: 'ok' }),
    getAppInfo: vi.fn(async (key: string) => ({ key, name: key, installed: true, version: '1.0', path: '', executablePath: '' })),
    getProcesses: vi.fn().mockResolvedValue([]),
    setUserProxy: vi.fn().mockResolvedValue(undefined),
    getProxySettings: vi.fn().mockResolvedValue({ proxyEnabled: true, proxyServer: '127.0.0.1:7897', autoConfigUrl: '', bypass: [], env: {} }),
  } as unknown as PlatformAdapter;
});

afterEach(() => {
  fs.rmSync(root, { recursive: true, force: true });
});

describe('Clash 入口状态探测', () => {
  it('并发的刷新共享同一次探测并使用 15 秒缓存窗口，非刷新优先读快照', async () => {
    const service = new GuardService(store, platform);
    const [a, b] = await Promise.all([service.status(true), service.status(true)]);
    expect(a.generatedAt).toBe(b.generatedAt);
    expect(a.proxy.url).toBe('http://127.0.0.1:7897');
    expect(probeEnvironmentMock).toHaveBeenCalledTimes(1);
    expect(probeEnvironmentMock.mock.calls[0][2]).toBe('http://127.0.0.1:7897');
    expect(probeEnvironmentMock.mock.calls[0][3]).toBe(15);

    const snapshot = await service.status(false);
    expect(snapshot.generatedAt).toBe(a.generatedAt);
    expect(probeEnvironmentMock).toHaveBeenCalledTimes(1);
  });
});

describe('启动门禁保留与轻量执行', () => {
  function prepareLaunch() {
    const service = new GuardService(store, platform);
    const launchApp = vi.fn().mockResolvedValue(1234);
    (platform as unknown as Record<string, unknown>).launchApp = launchApp;
    return { service, launchApp };
  }

  it('体检正常时以 Clash 入口启动参数拉起应用并写入可信地区', async () => {
    const { service, launchApp } = prepareLaunch();
    await service.status(true);
    expect(probeEnvironmentMock).toHaveBeenCalledTimes(1);
    await service.launch('codex', false, false);
    expect(launchApp).toHaveBeenCalledTimes(1);
    expect(launchApp.mock.calls[0][0]).toBe('codex');
    expect(launchApp.mock.calls[0][2][0]).toBe('--proxy-server=http://127.0.0.1:7897');
    expect(probeEnvironmentMock.mock.calls.at(-1)?.[3]).toBe(15);
    expect(store.getState().trustedIps.codex?.country).toBe('US');
  });

  it('体检有阻断项、地区变化未确认、运行中未确认关闭时仍然拦截启动', async () => {
    const { service, launchApp } = prepareLaunch();
    probeEnvironmentMock.mockResolvedValue({ ...probeResult, ip: { ...probeResult.ip, country: 'CN', timezone: 'Asia/Shanghai' } });
    await expect(service.launch('codex', false, false)).rejects.toThrow('启动前体检');
    expect(launchApp).not.toHaveBeenCalled();

    probeEnvironmentMock.mockResolvedValue(probeResult);
    (platform.getProcesses as ReturnType<typeof vi.fn>).mockResolvedValue([{ pid: 1, command: 'ChatGPT.exe' }]);
    await expect(service.launch('codex', false, false)).rejects.toThrow('正在运行');
    expect(launchApp).not.toHaveBeenCalled();

    (platform.getProcesses as ReturnType<typeof vi.fn>).mockResolvedValue([]);
    const state = store.getState();
    state.trustedIps.codex = { ip: '203.0.113.1', country: 'JP', region: 'Tokyo', regionKey: 'JP|Tokyo', city: 'Tokyo', timezone: 'Asia/Tokyo', trustedAt: new Date().toISOString() };
    store.saveState(state);
    await expect(service.launch('codex', false, false)).rejects.toThrow('地区已变化');
    expect(launchApp).not.toHaveBeenCalled();
    await service.launch('codex', false, true);
    expect(launchApp).toHaveBeenCalledTimes(1);
  });

  it('保存代理入口时更新配置并同步用户环境变量，但不改写系统代理', async () => {
    const service = new GuardService(store, platform);
    const result = await service.invoke('proxy-save', { proxy: '7897' });
    expect(result.ok).toBe(true);
    expect(store.getConfig().proxy.url).toBe('http://127.0.0.1:7897');
    expect(platform.setUserProxy).toHaveBeenCalledWith('http://127.0.0.1:7897', expect.stringContaining('localhost'));
    const saved = JSON.parse(fs.readFileSync(store.configPath, 'utf8'));
    expect(saved.failover).toBeUndefined();
    expect(saved.routing).toBeUndefined();
  });
});
