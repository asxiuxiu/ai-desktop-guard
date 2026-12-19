import type { AppKey, GuardConfig, LocalAppInfo, LocalProcess, NetworkLockStatus, SystemProxySettings, SystemStatus } from '../shared/types';
import { DarwinPlatform } from './darwin';
import { WindowsPlatform } from './windows';

export interface PlatformAdapter {
  readonly kind: 'darwin' | 'win32';
  getSystemStatus(config: GuardConfig): Promise<SystemStatus>;
  getAppInfo(key: AppKey, config: GuardConfig): Promise<LocalAppInfo>;
  getProcesses(key: AppKey, config: GuardConfig): Promise<LocalProcess[]>;
  closeApp(key: AppKey, config: GuardConfig): Promise<void>;
  launchApp(key: AppKey, config: GuardConfig, args: string[]): Promise<number | null>;
  getProxySettings(): Promise<SystemProxySettings>;
  applyProxy(proxyUrl: string, pacUrl: string | null, bypass: string[]): Promise<void>;
  restoreProxy(settings: SystemProxySettings): Promise<void>;
  setUserProxy(url: string | null, noProxy?: string): Promise<void>;
  getLockStatus(guardEnabled: boolean): Promise<NetworkLockStatus>;
  installLock(config: GuardConfig): Promise<void>;
  removeLock(): Promise<void>;
  alignSystem(config: GuardConfig): Promise<void>;
  restoreSystem(backup: { timezone: string; culture: string; geoId: number | null }): Promise<void>;
  auditApp(key: AppKey, config: GuardConfig): Promise<string[]>;
}

export function createPlatform(kind: NodeJS.Platform = process.platform): PlatformAdapter {
  if (kind === 'darwin') return new DarwinPlatform();
  if (kind === 'win32') return new WindowsPlatform();
  throw new Error(`当前平台 ${kind} 不受支持，AI 环境守卫支持 macOS 与 Windows。`);
}
