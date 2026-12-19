import { describe, expect, it } from 'vitest';
import vm from 'node:vm';
import defaultConfig from '../config.json';
import { normalizeDomain, normalizeProxyUrl, regionKey, regionName } from '../src/shared/utils';
import { appBypassRules, dnsResolverRules, generatePac, loadRules, noProxyRules, routeForHost } from '../src/main/rules';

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
  it('保留完整名单并优先使用海外规则', () => {
    expect(rules.direct.length).toBeGreaterThan(1500);
    expect(rules.proxy.length).toBeGreaterThan(2000);
    expect(rules.suffixes).toContain('cn');
    expect(routeForHost('api.kimi.com', rules)).toBe('DIRECT');
    expect(routeForHost('claude.ai', rules)).toBe('PROXY');
    expect(routeForHost('unknown.example.cn', rules)).toBe('DIRECT');
    expect(routeForHost('example.org', rules)).toBe('PROXY');
  });
  it('启动与 NO_PROXY 兜底只使用核心规则，避免命令行和环境变量过长', () => {
    const bypass = appBypassRules(config, rules);
    expect(bypass).toContain('*.kimi.com');
    expect(bypass).toContain('*.cn');
    expect(bypass).not.toContain('github.com');
    expect(bypass.join(';').length).toBeLessThan(8000);
    expect(noProxyRules(config, rules).join(',').length).toBeLessThan(8000);
  });
  it('禁止代理目标本机解析并保留直连白名单解析', () => {
    const bypass = appBypassRules(config, rules);
    const resolver = dnsResolverRules(bypass);
    expect(resolver).toContain('MAP * ~NOTFOUND');
    expect(resolver).toContain('EXCLUDE *.kimi.com');
    expect(resolver).toContain('EXCLUDE *.cn');
    expect(resolver.length).toBeLessThan(8000);
  });
  it('生成的 PAC 可在 JavaScript 引擎中执行', () => {
    const pac = generatePac(rules, 'http://127.0.0.1:15236');
    const sandbox: Record<string, unknown> = {};
    vm.runInNewContext(pac, sandbox);
    const find = sandbox.FindProxyForURL as (url: string, host: string) => string;
    expect(find('https://www.kimi.com', 'www.kimi.com')).toBe('DIRECT');
    expect(find('https://claude.ai', 'claude.ai')).toBe('PROXY 127.0.0.1:15236');
    expect(find('https://localhost', 'localhost')).toBe('DIRECT');
  });
});
