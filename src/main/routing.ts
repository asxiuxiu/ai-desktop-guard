import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import type { GuardConfig, RouteTest, RouteTestResult, RoutingStatus, SystemProxySettings } from '../shared/types';
import { normalizeDomain, normalizeProxyUrl, unique } from '../shared/utils';
import type { PlatformAdapter } from './platform';
import { curl, testTcp } from './process';
import { appBypassRules, generatePac, isForcedProxyHost, loadRules, noProxyRules, routeForHost, systemBypassRules } from './rules';
import type { Store } from './store';

interface RoutingBackup { active: boolean; capturedAt: string; settings: SystemProxySettings }
export const pacPath = '/proxy.pac';

export class RoutingService {
  constructor(private readonly store: Store, private readonly platform: PlatformAdapter, private readonly onChanged: () => void = () => {}) {}
  private pacUrl(config: GuardConfig): string { return `http://127.0.0.1:${config.routing.pacPort}${pacPath}`; }
  private backup(): RoutingBackup | null { return this.store.readJson<RoutingBackup | null>('routing-backup.json', null); }
  activeProxy(config: GuardConfig): string {
    const failover = this.store.readJson<{ mode: string; activeUrl?: string }>('proxy-failover.json', { mode: 'unknown' });
    return failover.mode === 'proxy' && failover.activeUrl ? failover.activeUrl : config.proxy.url;
  }
  relayUrl(config: GuardConfig): string { return `http://127.0.0.1:${config.failover.localProxyPort}`; }
  async status(config = this.store.getConfig()): Promise<RoutingStatus> {
    const rules = loadRules(config);
    const backup = this.backup();
    const proxyUrl = this.activeProxy(config);
    const [settings, proxyOk, pacOk] = await Promise.all([
      this.platform.getProxySettings().catch(() => null),
      testTcp(new URL(proxyUrl).hostname, Number(new URL(proxyUrl).port)),
      fetch(this.pacUrl(config).replace(pacPath, '/health'), { signal: AbortSignal.timeout(900) }).then(response => response.ok).catch(() => false),
    ]);
    const enabled = backup?.active === true;
    const autoConfigUrl = settings?.autoConfigUrl ?? '';
    return {
      enabled, effective: enabled && pacOk && autoConfigUrl === this.pacUrl(config), pacUrl: this.pacUrl(config), pacOk,
      proxyUrl, proxyOk, systemProxy: settings?.proxyEnabled ? settings.proxyServer || '已启用' : '未启用手动代理', autoConfigUrl,
      missingRules: enabled && autoConfigUrl !== this.pacUrl(config) ? 1 : 0, bypassCount: settings?.bypass.length ?? 0,
      domains: rules.direct, proxyDomains: rules.proxy.filter(domain => routeForHost(domain, rules) === 'PROXY'), suffixes: rules.suffixes, customDomains: rules.custom,
      lastTest: this.store.readJson<RouteTest | null>('route-test.json', null),
    };
  }
  async enable(): Promise<void> {
    const config = this.store.getConfig();
    const proxy = this.activeProxy(config);
    if (!normalizeProxyUrl(proxy)) throw new Error('代理地址无效，只允许本机 HTTP 代理。');
    let backup = this.backup();
    if (!backup?.active) {
      backup = { active: true, capturedAt: new Date().toISOString(), settings: await this.platform.getProxySettings() };
      this.store.writeJson('routing-backup.json', backup);
    }
    const rules = loadRules(config);
    fs.writeFileSync(path.join(this.store.stateDir, 'aiguard.pac'), generatePac(rules, proxy, this.relayUrl(config)), 'utf8');
    await this.platform.applyProxy(proxy, this.pacUrl(config), systemBypassRules(config, rules));
    await this.platform.setUserProxy(config.failover.enabled ? this.relayUrl(config) : proxy, noProxyRules(config, rules).join(','));
    this.store.log('route-enable', { proxy, domains: rules.direct.length, suffixes: rules.suffixes.length });
    this.onChanged();
  }
  async disable(): Promise<void> {
    const backup = this.backup();
    if (backup?.active) {
      await this.platform.restoreProxy(backup.settings);
      backup.active = false;
      this.store.writeJson('routing-backup.json', backup);
    }
    this.store.log('route-disable');
    this.onChanged();
  }
  async addDomain(input: string): Promise<void> {
    const domain = normalizeDomain(input);
    const config = this.store.getConfig();
    const rules = loadRules(config);
    if (isForcedProxyHost(domain, rules)) throw new Error(`${domain} 属于 AI 强制代理名单，不能设为直连。`);
    if (rules.direct.includes(domain)) throw new Error(`${domain} 已在直连名单中。`);
    config.routing.customDomains = unique([...config.routing.customDomains, domain]).sort();
    this.store.saveConfig(config);
    if (this.backup()?.active) await this.enable();
    this.store.log('route-add', { domain });
  }
  async removeDomain(input: string): Promise<void> {
    const domain = normalizeDomain(input);
    const config = this.store.getConfig();
    if (!config.routing.customDomains.includes(domain)) throw new Error('只能移除自定义域名。');
    config.routing.customDomains = config.routing.customDomains.filter(item => item !== domain);
    this.store.saveConfig(config);
    if (this.backup()?.active) await this.enable();
    this.store.log('route-remove', { domain });
  }
  async saveProxy(input: string): Promise<void> {
    const port = Number(input);
    const value = /^\d+$/.test(input.trim()) ? `http://127.0.0.1:${port}` : input;
    const proxy = normalizeProxyUrl(value);
    if (!proxy) throw new Error('请输入有效的本机 HTTP 代理地址或端口。');
    const config = this.store.getConfig();
    config.proxy.url = proxy;
    this.store.saveConfig(config);
    if (this.backup()?.active) await this.enable();
    this.store.log('proxy-save', { proxy });
  }
  buildLaunchArgs(config = this.store.getConfig()): string[] {
    const rules = loadRules(config);
    const bypass = this.backup()?.active ? appBypassRules(config, rules) : ['localhost', '127.0.0.1', '::1'];
    const extraSwitches = config.launch.extraSwitches.filter(item => item !== '--dns-prefetch-disable' && !item.startsWith('--host-resolver-rules='));
    return [
      `--proxy-server=${this.activeProxy(config)}`,
      `--proxy-bypass-list=${unique(bypass).join(';')}`,
      '--dns-prefetch-disable',
      ...extraSwitches,
    ];
  }
  async test(): Promise<RouteTest> {
    const config = this.store.getConfig();
    const rules = loadRules(config);
    const proxy = this.activeProxy(config);
    const targets = [{ name: 'Kimi', url: 'https://www.kimi.com/' }, { name: '百度', url: 'https://www.baidu.com/' }, { name: 'Claude', url: 'https://claude.ai/' }];
    const results: RouteTestResult[] = await Promise.all(targets.map(async target => {
      const route = routeForHost(new URL(target.url).hostname, rules);
      const marker = '\nAIGUARD_HTTP_CODE:';
      try {
        const output = await curl(target.url, { proxy: route === 'PROXY' ? proxy : undefined, direct: route === 'DIRECT', timeout: 12, writeOut: `${marker}%{http_code}` });
        const httpCode = Number(output.slice(output.lastIndexOf(marker) + marker.length)) || 0;
        const transportOk = httpCode > 0;
        return { ...target, route, httpCode, ok: transportOk, detail: transportOk ? `${route} 传输成功；HTTP ${httpCode}` : '未收到 HTTP 响应' };
      } catch (error) {
        return { ...target, route, httpCode: 0, ok: false, detail: error instanceof Error ? error.message : String(error) };
      }
    }));
    const result = { at: new Date().toISOString(), ok: results.every(item => item.ok), results };
    this.store.writeJson('route-test.json', result);
    this.store.log('route-test', { ok: result.ok });
    return result;
  }
}

export class PacServer {
  private server: http.Server | null = null;
  constructor(private readonly store: Store, private readonly port: number) {}
  async start(): Promise<void> {
    if (this.server) return;
    this.server = http.createServer((request, response) => {
      if (request.url === '/health') { response.writeHead(200, { 'Content-Type': 'application/json' }); response.end('{"ok":true}'); return; }
      if (request.url !== pacPath) { response.writeHead(404); response.end(); return; }
      const config = this.store.getConfig();
      const rules = loadRules(config);
      const failover = this.store.readJson<{ mode: string; activeUrl?: string }>('proxy-failover.json', { mode: 'unknown' });
      const proxy = failover.mode === 'proxy' && failover.activeUrl ? failover.activeUrl : config.proxy.url;
      response.writeHead(200, { 'Content-Type': 'application/x-ns-proxy-autoconfig', 'Cache-Control': 'no-cache' });
      response.end(generatePac(rules, proxy, `http://127.0.0.1:${config.failover.localProxyPort}`));
    });
    await new Promise<void>((resolve, reject) => {
      this.server!.once('error', reject);
      this.server!.listen(this.port, '127.0.0.1', () => resolve());
    });
  }
  async stop(): Promise<void> {
    if (!this.server) return;
    const server = this.server; this.server = null;
    await new Promise<void>(resolve => server.close(() => resolve()));
  }
  get listening(): boolean { return this.server?.listening ?? false; }
}
