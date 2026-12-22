import type { ActionResult, AppKey, GuardConfig, GuardStatus, SystemBackup, SystemProxySettings } from '../shared/types';
import { formatError, regionKey, regionName } from '../shared/utils';
import type { PlatformAdapter } from './platform';
import { appStatus } from './doctor';
import { probeEnvironment } from './probe';
import { RoutingService } from './routing';
import { FailoverService } from './failover';
import { GithubService } from './github';
import { connectionGuardStatus } from './guard';
import { loadRules, noProxyRules, routeForHost } from './rules';
import type { Store } from './store';

const emptyProxySettings: SystemProxySettings = { proxyEnabled: false, proxyServer: '', autoConfigUrl: '', bypass: [], env: {} };

export class GuardService {
  readonly routing: RoutingService;
  readonly failover: FailoverService;
  readonly github: GithubService;
  onBackground: () => void = () => {};
  constructor(readonly store: Store, readonly platform: PlatformAdapter, readonly testMode = false) {
    this.routing = new RoutingService(store, platform, () => this.onBackground());
    this.github = new GithubService(store, () => this.routing.activeProxy(this.store.getConfig()));
    this.failover = new FailoverService(store, platform, async url => {
      const backup = this.store.readJson<{ active?: boolean }>('github-backup.json', {});
      if (backup.active && url) await this.github.optimize();
      else if (backup.active) await this.github.restore();
    });
  }
  private snapshot(): GuardStatus | null { return this.store.readJson<GuardStatus | null>('last-status.json', null); }
  private mockStatus(): GuardStatus {
    const config = this.store.getConfig();
    const routing = this.store.readJson<{ active?: boolean }>('routing-backup.json', {});
    const now = new Date().toISOString();
    const ip = { ip: '203.0.113.42', country: 'US', countryName: 'United States', region: 'California', city: 'Los Angeles', timezone: 'America/Los_Angeles', org: 'Test Network', source: 'fixture' };
    const checks = [
      { name: '代理端口', status: 'PASS' as const, detail: '127.0.0.1:15236 可连接' },
      { name: '出口 IP', status: 'PASS' as const, detail: 'California, US · America/Los_Angeles' },
      { name: 'AI DNS 保护', status: 'PASS' as const, detail: '目标域名由 HTTP 代理远端解析' },
      { name: '本机 DNS 出口', status: 'INFO' as const, detail: '192.0.2.10 · United States' },
      { name: '地区一致', status: 'INFO' as const, detail: '首次成功启动后记录当前地区' },
      { name: '系统时区', status: 'WARN' as const, detail: '当前 Asia/Shanghai，应为 America/Los_Angeles' },
      { name: '单实例', status: 'PASS' as const, detail: '未运行' },
    ];
    const app = (key: AppKey) => ({ key, name: config.apps[key].displayName, installed: true, version: key === 'claude' ? '1.2.0' : '26.1.0', running: 0, trustedRegion: '', regionChanged: false, failures: 0, warnings: 1, checks, error: null });
    const apps = { claude: app('claude'), codex: app('codex') };
    const issueMode = process.env.AIGUARD_TEST_ISSUES === '1';
    if (issueMode) {
      Object.assign(apps.claude, { installed: false, version: '', failures: 0, warnings: 0, checks: [{ name: '应用安装', status: 'INFO', detail: '未在 /Applications 或用户 Applications 中找到 Claude；按需安装即可，不影响其他应用与当前代理保护' }], error: null });
      Object.assign(apps.codex, { failures: 2, warnings: 0, checks: [...checks, { name: '出口 IP', status: 'FAIL', detail: 'CN / Asia/Shanghai；要求 US / America/Los_Angeles' }, { name: '系统时区', status: 'FAIL', detail: '当前 Asia/Shanghai，应为 America/Los_Angeles' }] });
    }
    const enabled = routing.active === true;
    const rules = loadRules(config);
    const direct = rules.direct;
    return {
      generatedAt: now, platform: this.platform.kind, proxy: { url: config.proxy.url, configuredUrl: config.proxy.url, ok: true },
      routing: { enabled, effective: enabled, pacUrl: `http://127.0.0.1:${config.routing.pacPort}/proxy.pac`, pacOk: enabled, proxyUrl: config.proxy.url, proxyOk: true, systemProxy: '127.0.0.1:15236', autoConfigUrl: enabled ? `http://127.0.0.1:${config.routing.pacPort}/proxy.pac` : '', missingRules: 0, bypassCount: 42, domains: direct, proxyDomains: rules.proxy.filter(domain => routeForHost(domain, rules) === 'PROXY'), suffixes: rules.suffixes, customDomains: rules.custom, lastTest: null },
      failover: { enabled: config.failover.enabled, autoSwitch: config.failover.autoSwitch, mode: 'proxy', activeUrl: config.proxy.url, activeTool: 'Veee', failOpen: false, relayUrl: `http://127.0.0.1:${config.failover.localProxyPort}`, relayOk: config.failover.enabled, lastProbeAt: now, reason: '测试模式', candidates: [{ url: config.proxy.url, tool: 'Veee', reachable: true, latencyMs: 86, country: 'US', region: 'California', accepted: true, detail: 'US · California' }] },
      connectionGuard: { enabled: config.connectionGuard.enabled, running: config.connectionGuard.enabled, lastHeartbeat: now, monitoredApps: [], kills: 0, lastKillAt: null, detail: config.connectionGuard.enabled ? '后台守护运行中' : '已关闭' },
      github: { gitInstalled: true, proxy: config.proxy.url, httpProxy: '', httpsProxy: '', sshOptimized: false, backupExists: false, lastTest: null },
      ip, fraud: { score: 12, hosting: false, proxyFlag: true, isp: 'Test Network' }, dns: { ip: '192.0.2.10', geo: 'United States', country: 'US' }, skew: 1, direct: { ...ip, ip: '198.51.100.8', country: 'CN', countryName: 'China', region: 'Shanghai', timezone: 'Asia/Shanghai' },
      system: { timezone: 'Asia/Shanghai', culture: 'zh-CN', geoId: null, expectedTimezone: config.expected[this.platform.kind === 'win32' ? 'windowsTimezone' : 'timezone'], expectedCulture: config.expected.locale, expectedGeoId: config.expected.geoId, autoTimezone: issueMode },
      firewall: { mode: this.platform.kind === 'darwin' ? 'audit' : 'firewall', enabled: false, rules: 0, detail: this.platform.kind === 'darwin' ? '断线状态监测与直连连接审计已启用' : '未安装（可选，默认无需开启）' },
      apps, health: { fail: issueMode ? 2 : 0, warn: issueMode ? 0 : 2 }, cached: false,
    };
  }
  private statusInflight = new Map<number, Promise<GuardStatus>>();

  async status(refresh = false): Promise<GuardStatus> {
    if (refresh) this.onBackground();
    if (this.testMode) return this.mockStatus();
    if (!refresh) {
      const snapshot = this.snapshot();
      if (snapshot) return snapshot;
    }
    return this.collectStatus(refresh ? 15 : 45);
  }
  private collectStatus(probeMaxAge: number): Promise<GuardStatus> {
    const existing = this.statusInflight.get(probeMaxAge);
    if (existing) return existing;
    const task = this.buildStatus(probeMaxAge).finally(() => { this.statusInflight.delete(probeMaxAge); });
    this.statusInflight.set(probeMaxAge, task);
    return task;
  }
  private async buildStatus(probeMaxAge: number): Promise<GuardStatus> {
    const config = this.store.getConfig();
    const [failover, system, lock] = await Promise.all([this.failover.status(config), this.platform.getSystemStatus(config), this.platform.getLockStatus(config.connectionGuard.enabled)]);
    const probe = await probeEnvironment(this.store, config, failover.mode === 'proxy' ? failover.activeUrl : config.proxy.url, probeMaxAge);
    const state = this.store.getState();
    const [claude, codex, routing, github, connectionGuard] = await Promise.all([
      appStatus('claude', config, this.platform, probe, system, state.trustedIps.claude, state.lastVersions.claude, lock),
      appStatus('codex', config, this.platform, probe, system, state.trustedIps.codex, state.lastVersions.codex, lock),
      this.routing.status(config), this.github.status(config), connectionGuardStatus(this.store, config),
    ]);
    const apps = { claude, codex };
    const fail = claude.failures + codex.failures;
    const warn = claude.warnings + codex.warnings + (routing.enabled && !routing.effective ? 1 : 0);
    const status: GuardStatus = {
      generatedAt: new Date().toISOString(), platform: this.platform.kind,
      proxy: { url: probe.proxyUrl, configuredUrl: config.proxy.url, ok: probe.proxyOk },
      routing, failover, connectionGuard, github, ip: probe.ip, fraud: probe.fraud, dns: probe.dns,
      skew: probe.skew, direct: probe.direct, system, firewall: lock, apps, health: { fail, warn }, cached: probe.cached,
    };
    this.store.writeJson('last-status.json', status);
    return status;
  }
  async launch(key: AppKey, closeRunning: boolean, acceptNewRegion: boolean): Promise<void> {
    const config = this.store.getConfig();
    await this.failover.ensure('launch'); this.onBackground();
    const info = await this.platform.getAppInfo(key, config);
    if (!info.installed) throw new Error(info.error ?? `${info.name} 未安装`);
    const status = await this.collectStatus(0);
    const app = status.apps[key];
    if (app.failures) throw new Error(`启动前体检仍有 ${app.failures} 项阻断，请先在环境体检中处理。`);
    if (app.regionChanged && !acceptNewRegion) throw new Error('出口地区已变化，需要确认新地区后再启动。');
    if (app.running && !closeRunning) throw new Error(`${info.name} 正在运行，需要关闭旧实例后再启动。`);
    if (app.running) await this.platform.closeApp(key, config);
    await this.platform.launchApp(key, config, this.routing.buildLaunchArgs(config));
    if (status.ip) {
      const state = this.store.getState();
      state.trustedIps[key] = { ip: status.ip.ip, country: status.ip.country, region: status.ip.region, regionKey: regionKey(status.ip), city: status.ip.city, timezone: status.ip.timezone, trustedAt: new Date().toISOString() };
      state.lastVersions[key] = info.version;
      this.store.saveState(state);
    }
    this.store.log('launch', { app: key, version: info.version, proxy: status.proxy.url, region: regionName(status.ip) });
  }
  private async alignSystem(): Promise<void> {
    const config = this.store.getConfig();
    const system = await this.platform.getSystemStatus(config);
    const backup = this.store.readJson<SystemBackup | null>('system-backup.json', null);
    if (!backup) {
      this.store.writeJson('system-backup.json', { timezone: system.timezone, culture: system.culture, geoId: system.geoId, autoTimezone: system.autoTimezone, capturedAt: new Date().toISOString() });
    } else if (backup.autoTimezone == null && (system.timezone !== system.expectedTimezone || system.autoTimezone)) {
      this.store.writeJson('system-backup.json', { ...backup, autoTimezone: system.autoTimezone });
    }
    await this.platform.alignSystem(config);
    this.store.log('system-align', { timezone: config.expected.timezone, autoTimezoneDisabled: true });
  }
  private async repair(key: AppKey, allowSystemAlign: boolean): Promise<ActionResult> {
    const config = this.store.getConfig();
    const info = await this.platform.getAppInfo(key, config);
    if (!info.installed) return { ok: false, message: `${info.name} 尚未安装，请先使用“获取 ${info.name}”打开官方下载页。` };
    const before = await this.collectStatus(0);
    if (!before.apps[key].failures) return { ok: true, message: `${info.name} 当前没有阻断项，可以启动。` };
    const actions: string[] = [];
    try {
      await this.failover.ensure('repair');
      this.onBackground();
      actions.push('代理巡检');
      const routing = await this.routing.status(config);
      const failoverState = this.store.readJson<{ failOpen?: boolean }>('proxy-failover.json', {});
      if (routing.enabled && !routing.effective && !failoverState.failOpen) {
        await this.routing.enable();
        actions.push('分流修复');
      }
      if (allowSystemAlign) {
        const system = await this.platform.getSystemStatus(config);
        if (system.timezone !== system.expectedTimezone || system.culture !== system.expectedCulture || system.autoTimezone) {
          await this.alignSystem();
          actions.push('系统一致性对齐');
        }
      }
    } catch (error) {
      return { ok: false, message: `自动修复未完成：${formatError(error)}。已完成的操作会保留，原系统设置仍可从防护页恢复。` };
    }
    const after = await this.collectStatus(0);
    const remaining = after.apps[key].checks.filter(item => item.status === 'FAIL');
    this.store.log('repair', { app: key, actions, remaining: remaining.map(item => item.name) });
    if (!remaining.length) return { ok: true, message: `${info.name} 修复完成：${actions.join('、')}。现在可以启动。` };
    const detail = remaining.slice(0, 3).map(item => `${item.name}（${item.detail}）`).join('；');
    return { ok: false, message: `${actions.join('、')}已完成；仍有 ${remaining.length} 项需要手动处理：${detail}` };
  }
  async invoke(action: string, payload: Record<string, unknown> = {}): Promise<ActionResult> {
    try {
      if (this.testMode) return this.mockAction(action, payload);
      let message = '操作完成';
      switch (action) {
        case 'launch': await this.launch(payload.app as AppKey, payload.closeRunning === true, payload.acceptNewRegion === true); message = `${(payload.app as AppKey) === 'claude' ? 'Claude' : 'Codex'} 已使用当前代理与隐私参数启动`; break;
        case 'repair': return this.repair(payload.app as AppKey, payload.alignSystem === true);
        case 'route-enable': await this.routing.enable(); message = '智能分流已启用，原系统设置已备份'; break;
        case 'route-disable': await this.routing.disable(); message = '智能分流已关闭，系统设置已恢复'; break;
        case 'route-add': await this.routing.addDomain(String(payload.domain ?? '')); message = '自定义直连域名已添加'; break;
        case 'route-remove': await this.routing.removeDomain(String(payload.domain ?? '')); message = '自定义直连域名已移除'; break;
        case 'route-test': { const result = await this.routing.test(); message = result.ok ? '3 个目标均按预期路由完成传输' : '部分目标传输失败，请查看逐项结果'; return { ok: result.ok, message }; }
        case 'proxy-save': {
          await this.routing.saveProxy(String(payload.proxy ?? ''));
          await this.failover.ensure('proxy-save');
          if (!this.store.getConfig().failover.enabled && this.store.readJson<{ active?: boolean }>('github-backup.json', {}).active) await this.github.optimize();
          message = '代理端口已保存并同步到运行配置'; break;
        }
        case 'proxy-ensure': { const state = await this.failover.ensure('manual'); this.onBackground(); message = state.candidates.some(item => item.url === state.activeUrl && item.accepted) ? `已选择 ${state.activeTool} · ${state.activeUrl}` : state.reason; break; }
        case 'proxy-restore': await this.failover.restore(); message = '已恢复代理接管前的设置'; break;
        case 'github-optimize': { const result = await this.github.optimize(); return { ok: result.ok, message: result.detail }; }
        case 'github-test': { const result = await this.github.test(); return { ok: result.ok, message: result.detail }; }
        case 'github-restore': await this.github.restore(); message = 'GitHub 原配置已恢复'; break;
        case 'trust-region': {
          const status = await this.status(true); if (!status.ip) throw new Error('当前无法读取代理出口。');
          if (status.ip.country !== this.store.getConfig().expected.country || status.ip.timezone !== this.store.getConfig().expected.timezone) throw new Error('当前出口国家或时区不符合期望配置。');
          const state = this.store.getState();
          for (const key of ['claude', 'codex'] as AppKey[]) state.trustedIps[key] = { ip: status.ip.ip, country: status.ip.country, region: status.ip.region, regionKey: regionKey(status.ip), city: status.ip.city, timezone: status.ip.timezone, trustedAt: new Date().toISOString() };
          this.store.saveState(state); this.store.log('trust-region', { region: regionName(status.ip), ip: status.ip.ip }); message = `已记录可信地区：${regionName(status.ip)}`; break;
        }
        case 'system-align': await this.alignSystem(); message = '系统时区与区域已对齐，已关闭自动时区以防被系统改回，部分应用需要重新登录后生效'; break;
        case 'system-restore': {
          const backup = this.store.readJson<SystemBackup | null>('system-backup.json', null);
          if (!backup) throw new Error('没有找到系统设置备份。');
          await this.platform.restoreSystem(backup); this.store.log('system-restore'); message = '原系统设置已恢复'; break;
        }
        case 'lock-install': await this.platform.installLock(this.store.getConfig()); this.store.log('lock-install'); message = '按程序网络锁已安装'; break;
        case 'lock-remove': await this.platform.removeLock(); this.store.log('lock-remove'); message = '网络锁规则已移除'; break;
        case 'audit': {
          const findings = await this.platform.auditApp(payload.app as AppKey, this.store.getConfig());
          return { ok: findings.length === 0, message: findings.length ? `发现 ${findings.length} 条非回环连接：\n${findings.slice(0, 5).join('\n')}` : '未发现受保护应用的非回环 TCP 连接' };
        }
        case 'settings': {
          const config = this.store.getConfig();
          if (typeof payload.failoverEnabled === 'boolean') config.failover.enabled = payload.failoverEnabled;
          if (typeof payload.failoverAutoSwitch === 'boolean') config.failover.autoSwitch = payload.failoverAutoSwitch;
          if (typeof payload.guardEnabled === 'boolean') config.connectionGuard.enabled = payload.guardEnabled;
          this.store.saveConfig(config);
          if (!config.failover.enabled) await this.platform.setUserProxy(config.proxy.url, noProxyRules(config, loadRules(config)).join(','));
          this.onBackground(); this.store.log('settings', { failover: config.failover.enabled, guard: config.connectionGuard.enabled }); message = '防护设置已保存'; break;
        }
        default: throw new Error(`未知操作：${action}`);
      }
      return { ok: true, message };
    } catch (error) { return { ok: false, message: formatError(error) }; }
  }
  private async mockAction(action: string, payload: Record<string, unknown>): Promise<ActionResult> {
    const config = this.store.getConfig();
    switch (action) {
      case 'route-add': {
        const domain = String(payload.domain ?? '').trim().toLowerCase();
        if (!domain.includes('.')) return { ok: false, message: '请输入有效域名' };
        if (config.routing.customDomains.includes(domain)) return { ok: false, message: `${domain} 已在直连名单中。` };
        config.routing.customDomains.push(domain); this.store.saveConfig(config); return { ok: true, message: '自定义直连域名已添加' };
      }
      case 'route-remove': config.routing.customDomains = config.routing.customDomains.filter(item => item !== payload.domain); this.store.saveConfig(config); return { ok: true, message: '自定义直连域名已移除' };
      case 'route-enable': this.store.writeJson('routing-backup.json', { active: true, settings: emptyProxySettings }); return { ok: true, message: '智能分流已启用，原系统设置已备份' };
      case 'route-disable': this.store.writeJson('routing-backup.json', { active: false, settings: emptyProxySettings }); return { ok: true, message: '智能分流已关闭，系统设置已恢复' };
      case 'proxy-save': config.proxy.url = `http://127.0.0.1:${String(payload.proxy).replace(/\D/g, '') || '15236'}`; this.store.saveConfig(config); return { ok: true, message: '代理端口已保存并同步到运行配置' };
      case 'settings': if (typeof payload.failoverEnabled === 'boolean') config.failover.enabled = payload.failoverEnabled; if (typeof payload.failoverAutoSwitch === 'boolean') config.failover.autoSwitch = payload.failoverAutoSwitch; if (typeof payload.guardEnabled === 'boolean') config.connectionGuard.enabled = payload.guardEnabled; this.store.saveConfig(config); return { ok: true, message: '防护设置已保存' };
      case 'route-test': return { ok: true, message: '3 个目标均按预期路由完成传输' };
      case 'github-optimize': case 'github-test': return { ok: true, message: 'HTTPS 与 SSH 认证均成功' };
      case 'launch': return { ok: true, message: `${payload.app === 'claude' ? 'Claude' : 'Codex'} 已使用当前代理与隐私参数启动` };
      case 'repair': delete process.env.AIGUARD_TEST_ISSUES; return { ok: true, message: `${payload.app === 'claude' ? 'Claude' : 'Codex'} 修复完成：代理巡检、系统一致性对齐。现在可以启动。` };
      case 'trust-region': return { ok: true, message: '已记录可信地区：California, US' };
      case 'proxy-ensure': return { ok: true, message: '已选择 Veee · 当前代理' };
      case 'audit': return { ok: true, message: '未发现受保护应用的非回环 TCP 连接' };
      default: return { ok: true, message: '操作完成' };
    }
  }
}
