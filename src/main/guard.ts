import type { AppKey, GuardConfig, GuardDaemonStatus } from '../shared/types';
import type { PlatformAdapter } from './platform';
import { curl, testTcp } from './process';
import { proxyUrl } from './proxy';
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

interface AppOutage {
  since: number;
  tcpFailures: number;
  probeFailures: number;
  reason: 'tcp' | 'probe';
}

export class ConnectionGuardService {
  private busy = false;
  private lastTickAt = 0;
  private outages = new Map<AppKey, AppOutage>();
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
    const nowMs = Date.now();
    if (!config.connectionGuard.enabled || this.busy || nowMs - this.lastTickAt < Math.max(5000, config.connectionGuard.processPollMs || 0)) return;
    this.busy = true;
    this.lastTickAt = nowMs;
    const monitoredApps: AppKey[] = [];
    let detail = '未发现受保护应用进程';
    try {
      for (const key of ['claude', 'codex'] as AppKey[]) {
        const processes = await this.platform.getProcesses(key, config);
        if (!processes.length) { this.outages.delete(key); this.lastProbe.delete(key); continue; }
        monitoredApps.push(key);
        const argumentProxy = processes.map(item => item.command.match(/--proxy-server=(?:\"([^\"]+)\"|(\S+))/)?.slice(1).find(Boolean)).find(Boolean);
        const proxy = argumentProxy ?? proxyUrl(config);
        if (!proxy) {
          this.outages.delete(key);
          detail = `${key} 未配置代理，仅记录状态`;
          continue;
        }
        const url = new URL(proxy);
        const now = Date.now();
        let outage = this.outages.get(key);
        const tcpOk = await testTcp(url.hostname, Number(url.port), Math.max(1500, config.connectionGuard.tcpTimeoutMs));
        if (!tcpOk) {
          outage = this.recordFailure(key, now, 'tcp');
          outage.tcpFailures += 1;
        } else {
          if (outage) outage.tcpFailures = 0;
          if (now - (this.lastProbe.get(key) ?? 0) >= Math.max(300000, config.connectionGuard.probeIntervalMs)) {
            this.lastProbe.set(key, now);
            let reachable = false;
            for (const target of config.connectionGuard.appProbeUrls[key]) {
              try {
                await curl(target, { proxy, timeout: Math.ceil(config.connectionGuard.probeTimeoutMs / 1000) });
                reachable = true;
                break;
              } catch { /* 尝试该应用的备用服务地址。 */ }
            }
            if (reachable) {
              if (outage) this.store.log('connection-guard-recovered', { app: key, durationMs: now - outage.since });
              this.outages.delete(key);
              outage = undefined;
            } else {
              outage = this.recordFailure(key, now, 'probe');
              outage.probeFailures += 1;
            }
          }
        }
        if (outage) {
          const elapsed = Math.floor((now - outage.since) / 1000);
          detail = `${key} 实际服务不可达已持续 ${elapsed} 秒，保留进程等待重连`;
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
  private recordFailure(key: AppKey, now: number, reason: AppOutage['reason']): AppOutage {
    const existing = this.outages.get(key);
    if (existing) { existing.reason = reason; return existing; }
    const outage: AppOutage = { since: now, tcpFailures: 0, probeFailures: 0, reason };
    this.outages.set(key, outage);
    this.store.log('connection-guard-outage', { app: key, reason: reason === 'tcp' ? '代理端口不可达' : '实际服务地址全部不可达' });
    return outage;
  }
}
