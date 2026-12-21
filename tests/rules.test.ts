import { describe, expect, it } from 'vitest';
import vm from 'node:vm';
import defaultConfig from '../config.json';
import { normalizeDomain, normalizeProxyUrl, regionKey, regionName } from '../src/shared/utils';
import { appBypassRules, generatePac, isLocalHost, loadRules, noProxyRules, routeForHost } from '../src/main/rules';
import { RoutingService } from '../src/main/routing';
import type { Store } from '../src/main/store';
import type { PlatformAdapter } from '../src/main/platform';

const config = structuredClone(defaultConfig);
const rules = loadRules(config, process.cwd());

describe('域名与代理规范化', () => {
  it('接受常见域名写法并拒绝无效输入', () => {
    expect(normalizeDomain('  Kimi.COM. ')).toBe('kimi.com');
    expect(normalizeDomain('https://www.Baidu.com/s?wd=1')).toBe('www.baidu.com');
    expect(normalizeDomain('*.Example.org')).toBe('example.org');
    expect(() => normalizeDomain('bad domain')).toThrow();
    expect(() => normalizeDomain('localhost')).toThrow();
    expect(() => normalizeDomain('example.com/path')).toThrow();
  });
  it('只允许带端口的本机 HTTP 代理', () => {
    expect(normalizeProxyUrl('127.0.0.1:15236')).toBe('http://127.0.0.1:15236');
    expect(normalizeProxyUrl('http=127.0.0.1:7890;socks=127.0.0.1:7891')).toBe('http://127.0.0.1:7890');
    expect(normalizeProxyUrl('http://192.168.1.2:7890')).toBeNull();
    expect(normalizeProxyUrl('socks5://127.0.0.1:7890')).toBeNull();
  });
  it('按国家与州省生成可信地区键', () => {
    expect(regionKey({ country: 'US', region: 'California' })).toBe('US|California');
    expect(regionKey({ country: 'JP', region: '' })).toBe('JP');
    expect(regionName({ country: 'US', region: 'California' })).toBe('California, US');
  });
});

describe('路由规则与 PAC', () => {
  it('保留完整名单，AI 强制代理优先于自定义直连', () => {
    expect(rules.direct.length).toBeGreaterThan(1500);
    expect(rules.proxy.length).toBeGreaterThan(2000);
    expect(rules.suffixes).toContain('cn');
    expect(routeForHost('api.kimi.com', rules)).toBe('DIRECT');
    expect(routeForHost('claude.ai', rules)).toBe('PROXY');
    expect(routeForHost('api.openai.com', rules)).toBe('PROXY');
    expect(routeForHost('claude.app', rules)).toBe('PROXY');
    expect(routeForHost('unknown.example.cn', rules)).toBe('DIRECT');
    expect(routeForHost('example.org', rules)).toBe('PROXY');
    config.routing.customDomains.push('openai.com');
    const overridden = loadRules(config, process.cwd());
    expect(routeForHost('api.openai.com', overridden)).toBe('PROXY');
    expect(appBypassRules(config, overridden)).not.toContain('*.openai.com');
    config.routing.customDomains.pop();
  });
  it('识别本机、局域网与常见本地域名', () => {
    for (const host of ['localhost', 'printer.local', 'server.lan', '127.0.0.1', '10.1.2.3', '172.20.1.2', '192.168.1.2', '169.254.1.2', '100.64.1.2', '::1', 'fd00::1', 'fe80::1']) {
      expect(isLocalHost(host)).toBe(true);
    }
    for (const host of ['example.com', '172.32.1.1', '100.128.1.1', '2001:4860::8888']) expect(isLocalHost(host)).toBe(false);
  });
  it('Steam 网页走代理且内容下载优先直连', () => {
    expect(routeForHost('store.steampowered.com', rules)).toBe('PROXY');
    expect(routeForHost('steamcommunity.com', rules)).toBe('PROXY');
    expect(routeForHost('shared.fastly.steamstatic.com', rules)).toBe('PROXY');
    expect(routeForHost('cache12-lax1.steamcontent.com', rules)).toBe('DIRECT');
    expect(routeForHost('steampipe.akamaized.net', rules)).toBe('DIRECT');
    expect(routeForHost('dl.steam.clngaa.com', rules)).toBe('DIRECT');
    expect(routeForHost('steampowered.com.8686c.com', rules)).toBe('DIRECT');
  });
  it('启动与 NO_PROXY 兜底只使用核心规则，避免命令行和环境变量过长', () => {
    const bypass = appBypassRules(config, rules);
    expect(bypass).toContain('*.kimi.com');
    expect(bypass).toContain('*.steamcontent.com');
    expect(bypass).toContain('steampipe.akamaized.net');
    expect(noProxyRules(config, rules)).toContain('steamcontent.com');
    expect(bypass).toContain('*.cn');
    expect(bypass).not.toContain('github.com');
    expect(bypass.join(';').length).toBeLessThan(8000);
    expect(noProxyRules(config, rules).join(',').length).toBeLessThan(8000);
  });
  it('通过 HTTP 代理远端解析并避免全局 DNS 阻断导致应用退出', () => {
    const store = { readJson: (_name: string, fallback: unknown) => fallback } as unknown as Store;
    const routing = new RoutingService(store, {} as PlatformAdapter);
    const args = routing.buildLaunchArgs(config);
    expect(args).toContain(`--proxy-server=${config.proxy.url}`);
    expect(args).toContain('--dns-prefetch-disable');
    expect(args.some(arg => arg.startsWith('--host-resolver-rules='))).toBe(false);
  });
  it('生成的 PAC 可执行，强制代理并支持自适应未知域名', () => {
    const pac = generatePac(rules, 'http://127.0.0.1:15236', 'http://127.0.0.1:15239');
    const sandbox: Record<string, unknown> = {};
    vm.runInNewContext(pac, sandbox);
    const find = sandbox.FindProxyForURL as (url: string, host: string) => string;
    expect(find('https://www.kimi.com', 'www.kimi.com')).toBe('DIRECT');
    expect(find('https://claude.ai', 'claude.ai')).toBe('PROXY 127.0.0.1:15236');
    expect(find('https://api.openai.com', 'api.openai.com')).toBe('PROXY 127.0.0.1:15236');
    expect(find('https://store.steampowered.com', 'store.steampowered.com')).toBe('PROXY 127.0.0.1:15236');
    expect(find('https://cache12-lax1.steamcontent.com', 'cache12-lax1.steamcontent.com')).toBe('DIRECT');
    expect(find('https://steampipe.akamaized.net', 'steampipe.akamaized.net')).toBe('DIRECT');
    expect(find('https://unknown.example', 'unknown.example')).toBe('PROXY 127.0.0.1:15239');
    expect(find('http://192.168.1.8', '192.168.1.8')).toBe('DIRECT');
    expect(find('http://printer.local', 'printer.local')).toBe('DIRECT');
    expect(find('https://localhost', 'localhost')).toBe('DIRECT');
  });
});
