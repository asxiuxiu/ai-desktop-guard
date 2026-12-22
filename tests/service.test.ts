import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const probeEnvironmentMock = vi.hoisted(() => vi.fn());
vi.mock('../src/main/probe', () => ({ probeEnvironment: probeEnvironmentMock }));

import { GuardService } from '../src/main/service';
import { Store } from '../src/main/store';
import type { PlatformAdapter } from '../src/main/platform';

const probeResult = {
  proxyOk: true, proxyUrl: 'http://127.0.0.1:15236',
  ip: { ip: '203.0.113.42', country: 'US', countryName: 'United States', region: 'California', city: 'Los Angeles', timezone: 'America/Los_Angeles', org: 'Test', source: 'fixture' },
  fraud: { score: 1, hosting: false, proxyFlag: false, isp: 'Test' }, dns: null, skew: 0, direct: null, cached: false,
};

let root: string;
let store: Store;
let platform: PlatformAdapter;

beforeEach(() => {
  probeEnvironmentMock.mockReset();
  probeEnvironmentMock.mockResolvedValue(probeResult);
  root = fs.mkdtempSync(path.join(os.tmpdir(), 'aiguard-service-'));
  store = new Store(root);
  store.writeJson('proxy-failover.json', { mode: 'proxy', activeUrl: 'http://127.0.0.1:15236' });
  platform = {
    getSystemStatus: vi.fn().mockResolvedValue({ timezone: 'Pacific Standard Time', culture: 'en-US', geoId: 244, expectedTimezone: 'Pacific Standard Time', expectedCulture: 'en-US', expectedGeoId: 244, autoTimezone: false }),
    getLockStatus: vi.fn().mockResolvedValue({ mode: 'firewall', enabled: false, rules: 0, detail: 'ok' }),
    getAppInfo: vi.fn(async (key: string) => ({ key, name: key, installed: true, version: '1.0', path: '', executablePath: '' })),
    getProcesses: vi.fn().mockResolvedValue([]),
    getProxySettings: vi.fn().mockRejectedValue(new Error('no proxy settings')),
  } as unknown as PlatformAdapter;
});

afterEach(() => {
  fs.rmSync(root, { recursive: true, force: true });
});

describe('环境体检缓存与并发合并', () => {
  it('并发的刷新共享同一次探测并使用 15 秒缓存窗口，非刷新优先读快照', async () => {
    const service = new GuardService(store, platform);
    vi.spyOn(service.failover, 'status').mockResolvedValue({ mode: 'proxy', activeUrl: 'http://127.0.0.1:15236' } as Awaited<ReturnType<typeof service.failover.status>>);
    const [a, b] = await Promise.all([service.status(true), service.status(true)]);
    expect(a.generatedAt).toBe(b.generatedAt);
    expect(probeEnvironmentMock).toHaveBeenCalledTimes(1);
    expect(probeEnvironmentMock.mock.calls[0][3]).toBe(15);

    const snapshot = await service.status(false);
    expect(snapshot.generatedAt).toBe(a.generatedAt);
    expect(probeEnvironmentMock).toHaveBeenCalledTimes(1);
  });
});
