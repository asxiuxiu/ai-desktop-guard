import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import defaultConfig from '../../config.json';
import type { GuardConfig, GuardState, LogEntry, Preferences } from '../shared/types';
import { jsonParse } from './process';

export class Store {
  readonly root: string;
  readonly stateDir: string;
  readonly logsDir: string;
  readonly configPath: string;
  readonly statePath: string;
  readonly logPath: string;
  constructor(root?: string) {
    this.root = root ?? process.env.AIGUARD_HOME ?? path.join(os.homedir(), '.aiguard');
    this.stateDir = path.join(this.root, 'state');
    this.logsDir = path.join(this.root, 'logs');
    this.configPath = path.join(this.root, 'config.json');
    this.statePath = path.join(this.stateDir, 'state.json');
    this.logPath = path.join(this.logsDir, 'guard.jsonl');
    fs.mkdirSync(this.stateDir, { recursive: true });
    fs.mkdirSync(this.logsDir, { recursive: true });
  }
  readJson<T>(name: string, fallback: T): T {
    const file = path.isAbsolute(name) ? name : path.join(this.stateDir, name);
    try { return jsonParse(fs.readFileSync(file, 'utf8'), fallback); } catch { return fallback; }
  }
  writeJson(name: string, value: unknown): void {
    const file = path.isAbsolute(name) ? name : path.join(this.stateDir, name);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    const temp = `${file}.${process.pid}.tmp`;
    fs.writeFileSync(temp, `${JSON.stringify(value, null, 2)}\n`, 'utf8');
    fs.renameSync(temp, file);
  }
  getConfig(): GuardConfig {
    const defaults = structuredClone(defaultConfig) as GuardConfig;
    try {
      const saved = jsonParse(fs.readFileSync(this.configPath, 'utf8'), {}) as Partial<GuardConfig>;
      return {
        ...defaults, ...saved,
        expected: { ...defaults.expected, ...saved.expected }, proxy: { ...defaults.proxy, ...saved.proxy },
        routing: {
          ...defaults.routing, ...saved.routing,
          directDomains: [...new Set([...defaults.routing.directDomains, ...(saved.routing?.directDomains ?? [])])],
          forceProxyDomains: [...new Set([...defaults.routing.forceProxyDomains, ...(saved.routing?.forceProxyDomains ?? [])])],
        }, apps: { ...defaults.apps, ...saved.apps },
        ipPolicy: { ...defaults.ipPolicy, ...saved.ipPolicy }, clock: { ...defaults.clock, ...saved.clock },
        dns: { ...defaults.dns, ...saved.dns }, system: { ...defaults.system, ...saved.system },
        launch: { ...defaults.launch, ...saved.launch }, failover: { ...defaults.failover, ...saved.failover },
        connectionGuard: {
          ...defaults.connectionGuard, ...saved.connectionGuard,
          appProbeUrls: { ...defaults.connectionGuard.appProbeUrls, ...saved.connectionGuard?.appProbeUrls },
        },
      };
    } catch {
      this.saveConfig(defaults);
      return defaults;
    }
  }
  saveConfig(config: GuardConfig): void { this.writeJson(this.configPath, config); }
  getState(): GuardState {
    const saved = this.readJson<Partial<GuardState>>('state.json', {});
    return {
      trustedIps: saved.trustedIps ?? {}, lastVersions: saved.lastVersions ?? {},
      preferences: { theme: saved.preferences?.theme === 'light' ? 'light' : 'dark', closeToTray: saved.preferences?.closeToTray !== false },
    };
  }
  saveState(state: GuardState): void { this.writeJson('state.json', state); }
  getPreferences(): Preferences { return this.getState().preferences; }
  setPreferences(value: Partial<Preferences>): Preferences {
    const state = this.getState();
    state.preferences = { ...state.preferences, ...value };
    this.saveState(state);
    return state.preferences;
  }
  log(action: string, detail: Record<string, unknown> = {}): void {
    const entry: LogEntry = { at: new Date().toISOString(), action, detail };
    fs.appendFileSync(this.logPath, `${JSON.stringify(entry)}\n`, 'utf8');
  }
  getLogs(limit = 400): LogEntry[] {
    try {
      return fs.readFileSync(this.logPath, 'utf8').split(/\r?\n/).filter(Boolean).slice(-limit)
        .map(line => jsonParse<LogEntry | null>(line, null)).filter((entry): entry is LogEntry => entry !== null).reverse();
    } catch { return []; }
  }
}
