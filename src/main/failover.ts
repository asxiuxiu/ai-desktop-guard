import type { FailoverStatus, GuardConfig, ProxyCandidate, SystemProxySettings } from '../shared/types';
import { normalizeProxyUrl } from '../shared/utils';
import type { PlatformAdapter } from './platform';
import { safeRun, testTcp } from './process';
import { firstIp } from './probe';
import { ClashRescue } from './clash';
import { loadRules, noProxyRules, systemBypassRules } from './rules';
import type { Store } from './store';

interface FailoverState extends FailoverStatus {}
interface FailoverBackup { active: boolean; capturedAt: string; settings: SystemProxySettings }

export class FailoverService {
  constructor(private readonly store: Store, private readonly platform: PlatformAdapter, private readonly onProxyApplied: (url: string | null) => Promise<void> = async () => {}) {}
  private relay(config: GuardConfig): string { return `http://127.0.0.1:${config.failover.localProxyPort}`; }
  async status(config = this.store.getConfig()): Promise<FailoverStatus> {
    const url = new URL(this.relay(config));
    const saved = this.store.readJson<Partial<FailoverState>>('proxy-failover.json', {});
    return {
      enabled: config.failover.enabled, autoSwitch: config.failover.autoSwitch, mode: saved.mode ?? 'unknown', activeUrl: saved.activeUrl ?? config.proxy.url,
      activeTool: saved.activeTool ?? '当前代理', failOpen: saved.failOpen ?? false, relayUrl: this.relay(config),
      relayOk: await testTcp(url.hostname, Number(url.port), 500), lastProbeAt: saved.lastProbeAt ?? null,
      reason: saved.reason ?? '尚未巡检', candidates: saved.candidates ?? [],
    };
  }
  private async listeners(): Promise<Array<{ url: string; tool: string }>> {
    if (process.platform === 'darwin') {
      const result = await safeRun('lsof', ['-nP', '-iTCP', '-sTCP:LISTEN']);
      return result.stdout.split(/\r?\n/).flatMap(line => {
        const processName = line.trim().split(/\s+/)[0] ?? '';
        const match = line.match(/(?:127\.0\.0\.1|localhost):(\d+)\s+\(LISTEN\)/i);
        if (!match || !/veee|clash|verge|mihomo|sing|v2ray|xray/i.test(processName)) return [];
        return [{ url: `http://127.0.0.1:${match[1]}`, tool: processName }];
      });
    }
    const result = await safeRun('netstat.exe', ['-ano', '-p', 'tcp']);
    return result.stdout.split(/\r?\n/).flatMap(line => {
      const match = line.match(/TCP\s+127\.0\.0\.1:(\d+)\s+\S+\s+LISTENING\s+(\d+)/i);
      return match && [7890, 7897, 1080, 10808, 15235, 15236, 8080, 8888, 8889].includes(Number(match[1])) ? [{ url: `http://127.0.0.1:${match[1]}`, tool: '本机监听' }] : [];
    });
  }
  private async candidates(config: GuardConfig): Promise<Array<{ url: string; tool: string }>> {
    const settings = await this.platform.getProxySettings().catch(() => null);
    const previous = this.store.readJson<Partial<FailoverState>>('proxy-failover.json', {});
    const base = [
      { url: config.proxy.url, tool: 'Veee' },
      ...config.failover.extraCandidates.map(url => ({ url, tool: '自定义' })),
      ...['HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy'].map(name => ({ url: process.env[name] ?? settings?.env[name] ?? '', tool: '环境变量' })),
      { url: settings?.proxyServer ?? '', tool: '系统代理' },
      { url: previous.activeUrl ?? '', tool: previous.activeTool ?? '上次可用' },
    ];
    const listeners = await this.listeners();
    const all = [...base, ...listeners];
    const byUrl = new Map<string, { url: string; tool: string }>();
    for (const item of all) {
      const url = normalizeProxyUrl(item.url);
      if (!url || byUrl.has(url)) continue;
      if (Number(new URL(url).port) === config.failover.localProxyPort || Number(new URL(url).port) === config.routing.pacPort) continue;
      byUrl.set(url, { url, tool: item.tool });
    }
    return [...byUrl.values()];
  }
  async ensure(reason = 'manual', allowRescue = true): Promise<FailoverStatus> {
    const config = this.store.getConfig();
    if (!config.failover.enabled) return this.status(config);
    const probeStartedAt = new Date().toISOString();
    const previous = this.store.readJson<Partial<FailoverState>>('proxy-failover.json', {});
    let backup = this.store.readJson<FailoverBackup | null>('proxy-failover-backup.json', null);
    if (!backup?.active) {
      backup = { active: true, capturedAt: new Date().toISOString(), settings: await this.platform.getProxySettings() };
      this.store.writeJson('proxy-failover-backup.json', backup);
    }
    const candidates = await this.candidates(config);
    const preferredRegion = this.store.getState().trustedIps.claude?.region ?? this.store.getState().trustedIps.codex?.region ?? '';
    const results = await Promise.all(candidates.map(async (candidate): Promise<ProxyCandidate> => {
      const url = new URL(candidate.url);
      const started = Date.now();
      if (!await testTcp(url.hostname, Number(url.port), 1200)) return { ...candidate, reachable: false, latencyMs: null, accepted: false, detail: '端口不可连接' };
      const ip = await firstIp(candidate.url, false, config.failover.probeTimeoutSec);
      const regionMatch = !config.failover.requireRegionMatch || (ip?.country === config.expected.country && ip.timezone === config.expected.timezone && (!preferredRegion || ip.region === preferredRegion));
      const accepted = Boolean(ip && (regionMatch || config.failover.allowRegionMismatch));
      return { ...candidate, reachable: true, latencyMs: Date.now() - started, country: ip?.country, region: ip?.region, accepted, detail: ip ? `${ip.country} · ${ip.region || '地区未知'} · ${ip.timezone}` : '无法读取代理出口' };
    }));
    const healthy = results.filter(item => item.accepted);
    const explicitSelection = ['manual', 'proxy-save'].includes(reason.split(':')[0]);
    const allowSwitch = config.failover.autoSwitch || explicitSelection;
    if (!healthy.length && allowSwitch && allowRescue && config.failover.clashAutoSelect) {
      const rescued = await new ClashRescue(this.store).rescue(config, candidates.map(candidate => candidate.url));
      if (rescued) return this.ensure(`${reason}:clash-rescue`, false);
    }
    const sticky = healthy.find(item => item.url === previous.activeUrl);
    const preferred = healthy.sort((a, b) => {
      const aIndex = config.failover.preferTools.findIndex(tool => a.tool.toLowerCase().includes(tool.toLowerCase()));
      const bIndex = config.failover.preferTools.findIndex(tool => b.tool.toLowerCase().includes(tool.toLowerCase()));
      return (aIndex < 0 ? 99 : aIndex) - (bIndex < 0 ? 99 : bIndex) || (a.latencyMs ?? 99999) - (b.latencyMs ?? 99999);
    })[0];
    const currentUrl = previous.activeUrl || config.proxy.url;
    const current = results.find(item => item.url === currentUrl);
    const selected = sticky ?? (allowSwitch ? preferred ?? current : current);
    const keptCurrent = Boolean(selected && !selected.accepted);
    const changed = selected?.url !== previous.activeUrl || (selected ? previous.mode !== 'proxy' : previous.mode !== 'direct');
    const state: FailoverState = {
      enabled: true, autoSwitch: config.failover.autoSwitch, mode: selected ? 'proxy' : 'direct', activeUrl: selected?.url ?? config.proxy.url,
      activeTool: selected?.tool ?? '无可用代理', failOpen: !selected, relayUrl: this.relay(config), relayOk: true,
      lastProbeAt: probeStartedAt,
      reason: keptCurrent ? `${reason}：当前代理不可用，保持现有代理并等待恢复` : selected ? `${reason}：已选择可信地区代理` : `${reason}：没有地区匹配的可用代理，保持当前配置`,
      candidates: results,
    };
    this.store.writeJson('proxy-failover.json', state);
    if (changed || ((reason === 'launch' || reason === 'repair') && !await this.isApplied(state, config))) await this.apply(state, config);
    this.store.log('proxy-ensure', { mode: state.mode, activeUrl: state.activeUrl, reason, candidates: results.length });
    return { ...state, relayOk: await testTcp('127.0.0.1', config.failover.localProxyPort, 500) };
  }
  private async isApplied(state: FailoverState, config: GuardConfig): Promise<boolean> {
    const settings = await this.platform.getProxySettings().catch(() => null);
    if (!settings) return false;
    const relayUrl = this.relay(config);
    if (settings.env.HTTP_PROXY !== relayUrl || settings.env.HTTPS_PROXY !== relayUrl || settings.env.http_proxy !== relayUrl || settings.env.https_proxy !== relayUrl) return false;
    if (state.mode === 'direct') return !settings.proxyEnabled;
    const url = new URL(state.activeUrl);
    const routing = this.store.readJson<{ active?: boolean }>('routing-backup.json', {});
    const expectedPac = routing.active ? `http://127.0.0.1:${config.routing.pacPort}/proxy.pac` : '';
    const expectedServer = `${url.hostname.replace(/^\[|\]$/g, '')}:${url.port}`;
    return settings.proxyEnabled && settings.proxyServer === expectedServer && settings.autoConfigUrl === expectedPac;
  }
  private async apply(state: FailoverState, config: GuardConfig): Promise<void> {
    const settings = await this.platform.getProxySettings();
    const rules = loadRules(config);
    if (state.mode === 'proxy') {
      const routing = this.store.readJson<{ active?: boolean }>('routing-backup.json', {});
      await this.platform.applyProxy(state.activeUrl, routing.active ? `http://127.0.0.1:${config.routing.pacPort}/proxy.pac` : null, systemBypassRules(config, rules));
    } else {
      await this.platform.restoreProxy({ ...settings, proxyEnabled: false, autoConfigUrl: '', env: settings.env });
    }
    await this.platform.setUserProxy(this.relay(config), noProxyRules(config, rules).join(','));
    await this.onProxyApplied(state.mode === 'proxy' ? state.activeUrl : null);
  }
  async restore(): Promise<void> {
    const backup = this.store.readJson<FailoverBackup | null>('proxy-failover-backup.json', null);
    if (!backup?.active) throw new Error('没有找到代理接管前的备份。');
    await this.platform.restoreProxy(backup.settings);
    const config = this.store.getConfig();
    config.failover.enabled = false;
    this.store.saveConfig(config);
    backup.active = false;
    this.store.writeJson('proxy-failover-backup.json', backup);
    this.store.writeJson('proxy-failover.json', { enabled: false, mode: 'unknown', failOpen: false, reason: '已恢复接管前设置' });
    this.store.log('proxy-restore');
  }
}
