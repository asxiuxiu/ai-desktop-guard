import type { ActionResult, AppKey, GuardConfig, GuardStatus, SystemBackup, SystemProxySettings } from '../shared/types';
import { formatError, regionKey, regionName } from '../shared/utils';
import type { PlatformAdapter } from './platform';
import { appStatus } from './doctor';
import { probeEnvironment } from './probe';
import { GithubService } from './github';
import { connectionGuardStatus } from './guard';
import { buildLaunchArgs, localNoProxy, normalizeProxyInput, proxyUrl } from './proxy';
import { testTcp } from './process';
import type { Store } from './store';

const emptyProxySettings: SystemProxySettings = { proxyEnabled: false, proxyServer: '', autoConfigUrl: '', bypass: [], env: {} };

export class GuardService {
  readonly github: GithubService;
  onBackground: () => void = () => {};
  constructor(readonly store: Store, readonly platform: PlatformAdapter, readonly testMode = false) {
    this.github = new GithubService(store, () => this.proxyUrl());
  }
  proxyUrl(config = this.store.getConfig()): string { return proxyUrl(config); }
  private proxyReachable(proxy: string): Promise<boolean> {
    const url = new URL(proxy);
    return testTcp(url.hostname, Number(url.port), 1500);
  }
  private snapshot(): GuardStatus | null { return this.store.readJson<GuardStatus | null>('last-status.json', null); }
  private mockStatus(): GuardStatus {
    const config = this.store.getConfig();
    const now = new Date().toISOString();
    const proxy = proxyUrl(config);
    const ip = { ip: '203.0.113.42', country: 'US', countryName: 'United States', region: 'California', city: 'Los Angeles', timezone: 'America/Los_Angeles', org: 'Test Network', source: 'fixture' };
    const checks = [
      { name: '代理端口', status: 'PASS' as const, detail: new URL(proxy).port + ' 可连接' },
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
    return {
      generatedAt: now, platform: this.platform.kind, proxy: { url: proxy, configuredUrl: proxy, ok: true },
      connectionGuard: { enabled: config.connectionGuard.enabled, running: config.connectionGuard.enabled, lastHeartbeat: now, monitoredApps: [], kills: 0, lastKillAt: null, detail: config.connectionGuard.enabled ? '后台守护运行中' : '已关闭' },
      github: { gitInstalled: true, proxy, httpProxy: '', httpsProxy: '', sshOptimized: false, backupExists: false, lastTest: null },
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
    const proxy = proxyUrl(config);
    const [system, lock] = await Promise.all([this.platform.getSystemStatus(config), this.platform.getLockStatus(config.connectionGuard.enabled)]);
    const probe = await probeEnvironment(this.store, config, proxy, probeMaxAge);
    const state = this.store.getState();
    const [claude, codex, github, connectionGuard] = await Promise.all([
      appStatus('claude', config, this.platform, probe, system, state.trustedIps.claude, state.lastVersions.claude, lock),
      appStatus('codex', config, this.platform, probe, system, state.trustedIps.codex, state.lastVersions.codex, lock),
      this.github.status(config), connectionGuardStatus(this.store, config),
    ]);
    const apps = { claude, codex };
    const fail = claude.failures + codex.failures;
    const warn = claude.warnings + codex.warnings;
    const status: GuardStatus = {
      generatedAt: new Date().toISOString(), platform: this.platform.kind,
      proxy: { url: proxy, configuredUrl: proxy, ok: probe.proxyOk },
      connectionGuard, github, ip: probe.ip, fraud: probe.fraud, dns: probe.dns,
      skew: probe.skew, direct: probe.direct, system, firewall: lock, apps, health: { fail, warn }, cached: probe.cached,
    };
    this.store.writeJson('last-status.json', status);
    return status;
  }
  async launch(key: AppKey, closeRunning: boolean, acceptNewRegion: boolean): Promise<void> {
    const config = this.store.getConfig();
    const info = await this.platform.getAppInfo(key, config);
    if (!info.installed) throw new Error(info.error ?? `${info.name} 未安装`);
    const status = await this.collectStatus(15);
    const app = status.apps[key];
    if (app.failures) throw new Error(`启动前体检仍有 ${app.failures} 项阻断，请先在环境体检中处理。`);
    if (app.regionChanged && !acceptNewRegion) throw new Error('出口地区已变化，需要确认新地区后再启动。');
    if (app.running && !closeRunning) throw new Error(`${info.name} 正在运行，需要关闭旧实例后再启动。`);
    if (app.running) await this.platform.closeApp(key, config);
    await this.platform.launchApp(key, config, buildLaunchArgs(config));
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
    const before = await this.collectStatus(15);
    if (!before.apps[key].failures) return { ok: true, message: `${info.name} 当前没有阻断项，可以启动。` };
    const actions: string[] = [];
    try {
      const proxy = this.proxyUrl();
      if (!await this.proxyReachable(proxy)) {
        return { ok: false, message: `无法连接 Clash 代理入口（${proxy}），请先启动 Clash Verge 并确认本地代理端口正常。` };
      }
      actions.push('Clash 代理检查');
      if (allowSystemAlign) {
        const system = await this.platform.getSystemStatus(config);
        if (system.timezone !== system.expectedTimezone || system.culture !== system.expectedCulture || system.autoTimezone) {
          await this.alignSystem();
          actions.push('系统一致性对齐');
        }
      }
    } catch (error) {
      return { ok: false, message: `自动修复未完成：${formatError(error)}。已完成的操作会保留，系统设置仍可从防护页恢复。` };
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
        case 'launch': await this.launch(payload.app as AppKey, payload.closeRunning === true, payload.acceptNewRegion === true); message = `${(payload.app as AppKey) === 'claude' ? 'Claude' : 'Codex'} 已使用 Clash 入口与隐私参数启动`; break;
        case 'repair': return this.repair(payload.app as AppKey, payload.alignSystem === true);
        case 'proxy-save': {
          const proxy = normalizeProxyInput(String(payload.proxy ?? ''));
          const config = this.store.getConfig();
          config.proxy.url = proxy;
          this.store.saveConfig(config);
          await this.platform.setUserProxy(proxy, localNoProxy);
          if (this.store.readJson<{ active?: boolean }>('github-backup.json', {}).active) await this.github.syncProxy(proxy);
          this.store.log('proxy-save', { proxy });
          message = 'Clash 代理入口已保存，已同步到用户环境变量与 GitHub 配置';
          break;
        }
        case 'proxy-check': {
          const proxy = this.proxyUrl();
          const ok = await this.proxyReachable(proxy);
          return { ok, message: ok ? `Clash 代理入口连接正常（${proxy}）` : `Clash 代理入口不可连接（${proxy}），请检查 Clash Verge 是否运行` };
        }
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
          if (typeof payload.guardEnabled === 'boolean') config.connectionGuard.enabled = payload.guardEnabled;
          this.store.saveConfig(config);
          this.store.log('settings', { guard: config.connectionGuard.enabled }); message = '防护设置已保存'; break;
        }
        default: throw new Error(`未知操作：${action}`);
      }
      return { ok: true, message };
    } catch (error) { return { ok: false, message: formatError(error) }; }
  }
  private async mockAction(action: string, payload: Record<string, unknown>): Promise<ActionResult> {
    const config = this.store.getConfig();
    switch (action) {
      case 'proxy-save': config.proxy.url = normalizeProxyInput(String(payload.proxy ?? '7897')); this.store.saveConfig(config); return { ok: true, message: 'Clash 代理入口已保存，已同步到用户环境变量与 GitHub 配置' };
      case 'settings': if (typeof payload.guardEnabled === 'boolean') config.connectionGuard.enabled = payload.guardEnabled; this.store.saveConfig(config); return { ok: true, message: '防护设置已保存' };
      case 'proxy-check': return { ok: true, message: 'Clash 代理入口连接正常' };
      case 'github-optimize': case 'github-test': return { ok: true, message: 'HTTPS 与 SSH 认证均成功' };
      case 'launch': return { ok: true, message: `${payload.app === 'claude' ? 'Claude' : 'Codex'} 已使用 Clash 入口与隐私参数启动` };
      case 'repair': delete process.env.AIGUARD_TEST_ISSUES; return { ok: true, message: `${payload.app === 'claude' ? 'Claude' : 'Codex'} 修复完成：Clash 代理检查、系统一致性对齐。现在可以启动。` };
      case 'trust-region': return { ok: true, message: '已记录可信地区：California, US' };
      case 'audit': return { ok: true, message: '未发现受保护应用的非回环 TCP 连接' };
      default: return { ok: true, message: '操作完成' };
    }
  }
}
