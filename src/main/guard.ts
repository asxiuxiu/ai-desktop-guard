import type { AppKey, GuardConfig, GuardDaemonStatus } from '../shared/types';
import type { PlatformAdapter } from './platform';
import { curl, testTcp } from './process';
import type { Store } from './store';

interface GuardStateFile { lastHeartbeat: string | null; monitoredApps: AppKey[]; kills: number; lastKillAt: string | null; detail: string }

export async function connectionGuardStatus(store: Store, config: GuardConfig): Promise<GuardDaemonStatus> {
  const heartbeat = store.readJson<{ at?: string; pid?: number }>('background.json', {});
  const saved = store.readJson<Partial<GuardStateFile>>('connection-guard.json', {});
  const running = Boolean(heartbeat.at && Date.now() - Date.parse(heartbeat.at) < 10000 && heartbeat.pid);
  return {
    enabled: config.connectionGuard.enabled, running, lastHeartbeat: saved.lastHeartbeat ?? null,
    monitoredApps: saved.monitoredApps ?? [], kills: saved.kills ?? 0, lastKillAt: saved.lastKillAt ?? null,
    detail: !config.connectionGuard.enabled ? '已关闭' : running ? (saved.detail ?? '后台守护运行中') : '后台守护未运行',
  };
}

export class ConnectionGuardService {
  private busy = false;
  private tcpFailures = new Map<AppKey, number>();
  private probeFailures = new Map<AppKey, number>();
  private lastProbe = new Map<AppKey, number>();
  private lastWrite = 0;
  private kills = 0;
  private lastKillAt: string | null = null;
  constructor(private readonly store: Store, private readonly platform: PlatformAdapter) {
    const saved = store.readJson<{ kills?: number; lastKillAt?: string }>('connection-guard.json', {});
    this.kills = saved.kills ?? 0; this.lastKillAt = saved.lastKillAt ?? null;
  }
  async tick(): Promise<void> {
    const config = this.store.getConfig();
    if (!config.connectionGuard.enabled || this.busy) return;
    this.busy = true;
    const monitoredApps: AppKey[] = [];
    let detail = '未发现受保护应用进程';
    try {
      for (const key of ['claude', 'codex'] as AppKey[]) {
        const processes = await this.platform.getProcesses(key, config);
        if (!processes.length) { this.tcpFailures.set(key, 0); this.probeFailures.set(key, 0); continue; }
        monitoredApps.push(key);
        const failover = this.store.readJson<{ mode?: string; activeUrl?: string; failOpen?: boolean }>('proxy-failover.json', {});
        const argumentProxy = processes.map(item => item.command.match(/--proxy-server=(?:\"([^\"]+)\"|(\S+))/)?.slice(1).find(Boolean)).find(Boolean);
        const proxy = argumentProxy ?? (failover.mode === 'proxy' ? failover.activeUrl : config.proxy.url);
        if (!proxy || failover.failOpen) {
          await this.cut(key, config, '代理进入直连兜底，已阻止受保护应用直连');
          detail = `${key} 因直连兜底被切断`;
          continue;
        }
        const url = new URL(proxy);
        const tcpOk = await testTcp(url.hostname, Number(url.port), config.connectionGuard.tcpTimeoutMs);
        const tcpCount = tcpOk ? 0 : (this.tcpFailures.get(key) ?? 0) + 1;
        this.tcpFailures.set(key, tcpCount);
        const now = Date.now();
        if (tcpOk && now - (this.lastProbe.get(key) ?? 0) >= config.connectionGuard.probeIntervalMs) {
          this.lastProbe.set(key, now);
          try {
            await curl(config.connectionGuard.probeUrl, { proxy, timeout: Math.ceil(config.connectionGuard.probeTimeoutMs / 1000) });
            this.probeFailures.set(key, 0);
          } catch { this.probeFailures.set(key, (this.probeFailures.get(key) ?? 0) + 1); }
        }
        if (tcpCount >= config.connectionGuard.tcpFailureThreshold || (this.probeFailures.get(key) ?? 0) >= config.connectionGuard.probeFailureThreshold) {
          await this.cut(key, config, tcpCount >= config.connectionGuard.tcpFailureThreshold ? '代理端口连续不可达' : '代理隧道连续探测失败');
          detail = `${key} 已切断：${tcpCount >= config.connectionGuard.tcpFailureThreshold ? '端口不可达' : '隧道不可用'}`;
        } else detail = `正在监控 ${monitoredApps.join(' / ')} · ${proxy}`;
      }
    } finally {
      this.busy = false;
      if (Date.now() - this.lastWrite > 1800 || monitoredApps.length) {
        this.lastWrite = Date.now();
        const state: GuardStateFile = { lastHeartbeat: new Date().toISOString(), monitoredApps, kills: this.kills, lastKillAt: this.lastKillAt, detail };
        this.store.writeJson('connection-guard.json', state);
      }
    }
  }
  private async cut(key: AppKey, config: GuardConfig, reason: string): Promise<void> {
    await this.platform.closeApp(key, config);
    this.kills += 1; this.lastKillAt = new Date().toISOString();
    this.tcpFailures.set(key, 0); this.probeFailures.set(key, 0);
    this.store.log('connection-guard-cut', { app: key, reason });
  }
}
