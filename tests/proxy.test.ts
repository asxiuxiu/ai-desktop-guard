import { describe, expect, it } from 'vitest';
import { buildLaunchArgs, normalizeProxyInput, proxyUrl } from '../src/main/proxy';
import defaultConfig from '../config.json';
import type { GuardConfig } from '../src/shared/types';

describe('Clash 入口代理参数', () => {
  it('支持纯端口或完整 URL，拒绝非本机或非 HTTP 代理', () => {
    expect(normalizeProxyInput('7897')).toBe('http://127.0.0.1:7897');
    expect(normalizeProxyInput('http://127.0.0.1:7890')).toBe('http://127.0.0.1:7890');
    expect(() => normalizeProxyInput('http://192.168.1.5:7890')).toThrow();
    expect(() => normalizeProxyInput('socks5://127.0.0.1:7890')).toThrow();
  });

  it('启动参数固定使用 Clash 入口并保留防泄露参数，不被旧配置覆盖', () => {
    const config = structuredClone(defaultConfig) as GuardConfig;
    config.proxy.url = 'http://127.0.0.1:7897';
    config.launch.extraSwitches = ['--proxy-server=http://127.0.0.1:15236', '--disable-quic'];
    const args = buildLaunchArgs(config);
    expect(args[0]).toBe('--proxy-server=http://127.0.0.1:7897');
    expect(args.filter(a => a.startsWith('--proxy-server='))).toHaveLength(1);
    expect(args).toContain('--disable-quic');
    expect(proxyUrl(config)).toBe('http://127.0.0.1:7897');
  });
});
