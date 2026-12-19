export type AppKey = 'claude' | 'codex';
export type PageKey = 'home' | 'network' | 'doctor' | 'logs' | 'shield';
export type CheckLevel = 'PASS' | 'WARN' | 'FAIL' | 'INFO';
export type Theme = 'dark' | 'light';

export interface GuardConfig {
  version: number;
  expected: {
    country: string; countryName: string; timezone: string; windowsTimezone: string;
    locale: string; geoId: number;
  };
  proxy: { url: string; socksUrl: string };
  routing: { pacPort: number; directDomains: string[]; customDomains: string[] };
  apps: Record<AppKey, {
    displayName: string; packageName: string; appId: string; processName: string; exeRelative: string;
  }>;
  ipPolicy: { pin: boolean; regionPin: boolean; blockOnChange: boolean; maxFraudScore: number; warnOnHosting: boolean; warnOnProxyFlag: boolean };
  clock: { maxSkewSeconds: number };
  dns: { requireCountryMatch: boolean };
  system: { requireTimezoneMatch: boolean; warnOnCultureMismatch: boolean };
  launch: { extraSwitches: string[] };
  failover: {
    enabled: boolean; requireRegionMatch: boolean; allowRegionMismatch: boolean; clashAutoSelect: boolean;
    probeTimeoutSec: number; throttleSeconds: number; watchIntervalMinutes: number;
    preferTools: string[]; clashRegionNodePattern: string; extraCandidates: string[]; localProxyPort: number;
  };
  connectionGuard: {
    enabled: boolean; loopDelayMs: number; processPollMs: number; tcpTimeoutMs: number;
    tcpFailureThreshold: number; probeIntervalMs: number; probeTimeoutMs: number;
    probeConnectTimeoutMs: number; probeUrl: string; probeFailureThreshold: number;
    triggerFailover: boolean; failoverCooldownSec: number;
  };
}

export interface IpInfo {
  ip: string; country: string; countryName: string; region: string; city: string;
  timezone: string; org: string; source: string;
}
export interface FraudInfo { score: number | null; hosting: boolean | null; proxyFlag: boolean | null; isp: string }
export interface DnsInfo { ip: string; geo: string; country: string }
export interface CheckItem { name: string; status: CheckLevel; detail: string }
export interface TrustedRegion { ip: string; country: string; region: string; regionKey: string; city: string; timezone: string; trustedAt: string }
export interface AppStatus {
  key: AppKey; name: string; installed: boolean; version: string; running: number;
  lastVersion?: string; trustedIp?: string; trustedRegion: string; regionChanged: boolean;
  failures: number; warnings: number; checks: CheckItem[]; error: string | null;
}
export interface RouteTestResult { name: string; url: string; route: 'DIRECT' | 'PROXY'; httpCode: number; ok: boolean; detail: string }
export interface RouteTest { at: string; ok: boolean; results: RouteTestResult[] }
export interface RoutingStatus {
  enabled: boolean; effective: boolean; pacUrl: string; pacOk: boolean; proxyUrl: string; proxyOk: boolean;
  systemProxy: string; autoConfigUrl: string; missingRules: number; bypassCount: number;
  domains: string[]; proxyDomains: string[]; suffixes: string[]; customDomains: string[]; lastTest: RouteTest | null;
}
export interface ProxyCandidate {
  url: string; tool: string; reachable: boolean; latencyMs: number | null;
  country?: string; region?: string; accepted: boolean; detail: string;
}
export interface FailoverStatus {
  enabled: boolean; mode: 'proxy' | 'direct' | 'unknown'; activeUrl: string; activeTool: string;
  failOpen: boolean; relayUrl: string; relayOk: boolean; lastProbeAt: string | null;
  reason: string; candidates: ProxyCandidate[];
}
export interface GuardDaemonStatus {
  enabled: boolean; running: boolean; lastHeartbeat: string | null; monitoredApps: AppKey[];
  kills: number; lastKillAt: string | null; detail: string;
}
export interface GithubTest { at: string; ok: boolean; httpsOk: boolean; httpsMs: number; sshOk: boolean; sshMs: number; proxy: string; sshRoute: string; detail: string }
export interface GithubStatus {
  gitInstalled: boolean; proxy: string; httpProxy: string; httpsProxy: string;
  sshOptimized: boolean; backupExists: boolean; lastTest: GithubTest | null;
}
export interface SystemStatus {
  timezone: string; culture: string; geoId: number | null; expectedTimezone: string;
  expectedCulture: string; expectedGeoId: number; autoTimezone: boolean;
}
export interface SystemBackup {
  timezone: string; culture: string; geoId: number | null; autoTimezone?: boolean; capturedAt?: string;
}
export interface NetworkLockStatus { mode: 'firewall' | 'audit'; enabled: boolean; rules: number; detail: string }
export interface GuardStatus {
  generatedAt: string; platform: 'darwin' | 'win32'; proxy: { url: string; configuredUrl: string; ok: boolean };
  routing: RoutingStatus; failover: FailoverStatus; connectionGuard: GuardDaemonStatus;
  github: GithubStatus; ip: IpInfo | null; fraud: FraudInfo | null; dns: DnsInfo | null;
  skew: number | null; direct: IpInfo | null; system: SystemStatus; firewall: NetworkLockStatus;
  apps: Record<AppKey, AppStatus>; health: { fail: number; warn: number }; cached: boolean;
}
export interface LogEntry { at: string; action: string; detail: Record<string, unknown> }
export interface ActionResult { ok: boolean; message: string; status?: GuardStatus }
export interface Preferences { theme: Theme; closeToTray: boolean }
export interface GuardState {
  trustedIps: Partial<Record<AppKey, TrustedRegion>>;
  lastVersions: Partial<Record<AppKey, string>>;
  preferences: Preferences;
}

export interface SystemProxySettings {
  service?: string; proxyEnabled: boolean; proxyServer: string; autoConfigUrl: string;
  bypass: string[]; env: Record<string, string | null>;
}
export interface LocalProcess { pid: number; command: string }
export interface LocalAppInfo { key: AppKey; name: string; installed: boolean; version: string; path: string; executablePath: string; error?: string }

export interface UpdateAssetInfo { name: string; size: number; sha512: string; downloadUrl: string }
export interface UpdateCheckResult {
  currentVersion: string; latestVersion: string; available: boolean; tagName: string;
  publishedAt: string; notes: string; asset: UpdateAssetInfo | null;
}
export interface UpdateDownloadResult { fileName: string; path: string; verified: boolean }
export interface UpdateProgress { fileName: string; downloaded: number; total: number; percent: number }

export interface GuardBridge {
  getStatus(refresh?: boolean): Promise<GuardStatus>;
  getConfig(): Promise<GuardConfig>;
  getPreferences(): Promise<Preferences>;
  setPreferences(value: Partial<Preferences>): Promise<Preferences>;
  getLogs(): Promise<LogEntry[]>;
  invoke(action: string, payload?: Record<string, unknown>): Promise<ActionResult>;
  openPath(kind: 'config' | 'data' | 'logs'): Promise<void>;
  checkForUpdates(): Promise<UpdateCheckResult>;
  downloadUpdate(assetName: string): Promise<UpdateDownloadResult>;
  openUpdate(fileName: string): Promise<void>;
  openAppDownload(app: AppKey): Promise<void>;
  openReleasePage(): Promise<void>;
  onUpdateAvailable(callback: (info: UpdateCheckResult) => void): () => void;
  onUpdateProgress(callback: (progress: UpdateProgress) => void): () => void;
  platform: 'darwin' | 'win32';
}
