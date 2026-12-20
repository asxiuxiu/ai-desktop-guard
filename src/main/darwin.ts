import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import type { AppKey, GuardConfig, LocalAppInfo, LocalProcess, NetworkLockStatus, SystemBackup, SystemProxySettings, SystemStatus } from '../shared/types';
import type { PlatformAdapter } from './platform';
import { run, safeRun } from './process';
import { delay, normalizeLocale, normalizeProxyUrl } from '../shared/utils';

const appNames: Record<AppKey, string[]> = { claude: ['Claude'], codex: ['Codex', 'ChatGPT'] };
const envNames = ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy'];

function proxyEnabled(output: string): boolean { return /^Enabled:\s*Yes/im.test(output); }
function proxyValue(output: string, key: string): string { return output.match(new RegExp(`^${key}:\\s*(.*)$`, 'im'))?.[1]?.trim() ?? ''; }
export function parseAutoConfigUrl(output: string): string {
  const value = proxyValue(output, 'URL');
  const enabled = proxyValue(output, 'Enabled');
  return /^Yes$/i.test(enabled) && value && !/^Enabled:/i.test(value) ? value : '';
}
export function timezoneFromLocaltime(target: string): string {
  const marker = '/zoneinfo/';
  const index = target.indexOf(marker);
  return index >= 0 ? target.slice(index + marker.length) : '';
}
export function parseAutoTimezonePreference(output: string): boolean {
  return /^(1|true|yes)$/i.test(output.trim());
}
function readSystemTimezone(): string {
  try {
    const timezone = timezoneFromLocaltime(fs.realpathSync('/etc/localtime'));
    if (timezone) return timezone;
  } catch { /* 回退到 Node 时区结果 */ }
  return Intl.DateTimeFormat().resolvedOptions().timeZone;
}
function timezoneHelper(): string | null {
  const candidates = [
    process.env.AIGUARD_TZ_HELPER,
    process.resourcesPath ? path.join(process.resourcesPath, 'assets', 'bin', 'tm-autotz') : null,
    path.join(process.cwd(), 'assets', 'bin', 'tm-autotz'),
  ];
  for (const candidate of candidates) {
    if (candidate && fs.existsSync(candidate)) return candidate;
  }
  return null;
}
function shellQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

export class DarwinPlatform implements PlatformAdapter {
  readonly kind = 'darwin' as const;
  private async autoTimezoneEnabled(): Promise<boolean> {
    const helper = timezoneHelper();
    if (helper) {
      const result = await safeRun(helper, [], { timeout: 5000 });
      const value = result.stdout.trim();
      if (result.code === 0 && (value === 'on' || value === 'off')) return value === 'on';
    }
    const result = await safeRun('plutil', ['-extract', 'Active', 'raw', '-o', '-', '/Library/Preferences/com.apple.timezone.auto.plist']);
    return parseAutoTimezonePreference(result.stdout);
  }
  async getSystemStatus(config: GuardConfig): Promise<SystemStatus> {
    const [localeResult, autoTimezone] = await Promise.all([
      safeRun('defaults', ['read', '-g', 'AppleLocale']),
      this.autoTimezoneEnabled(),
    ]);
    return {
      timezone: readSystemTimezone(),
      culture: normalizeLocale(localeResult.stdout || Intl.DateTimeFormat().resolvedOptions().locale),
      geoId: null, expectedTimezone: config.expected.timezone,
      expectedCulture: config.expected.locale, expectedGeoId: config.expected.geoId, autoTimezone,
    };
  }
  private appPath(key: AppKey): string | null {
    const home = os.homedir();
    for (const name of appNames[key]) {
      for (const base of ['/Applications', path.join(home, 'Applications')]) {
        const candidate = path.join(base, `${name}.app`);
        if (fs.existsSync(path.join(candidate, 'Contents', 'Info.plist'))) return candidate;
      }
    }
    return null;
  }
  async getAppInfo(key: AppKey, config: GuardConfig): Promise<LocalAppInfo> {
    const appPath = this.appPath(key);
    const name = config.apps[key].displayName;
    if (!appPath) return { key, name, installed: false, version: '', path: '', executablePath: '', error: `未在 /Applications 或用户 Applications 中找到 ${name}` };
    const bundle = await safeRun('defaults', ['read', path.join(appPath, 'Contents', 'Info'), 'CFBundleShortVersionString']);
    const executableName = await safeRun('defaults', ['read', path.join(appPath, 'Contents', 'Info'), 'CFBundleExecutable']);
    const executablePath = path.join(appPath, 'Contents', 'MacOS', executableName.stdout || appNames[key][0]);
    return { key, name, installed: true, version: bundle.stdout || '未知', path: appPath, executablePath };
  }
  async getProcesses(key: AppKey, _config: GuardConfig): Promise<LocalProcess[]> {
    const result = await safeRun('ps', ['-axo', 'pid=,command=']);
    const names = appNames[key];
    return result.stdout.split(/\r?\n/).flatMap(line => {
      const match = line.trim().match(/^(\d+)\s+(.+)$/);
      if (!match) return [];
      const command = match[2];
      if (!names.some(name => command.includes(`/${name}.app/Contents/MacOS/`) && !command.includes('Helper'))) return [];
      return [{ pid: Number(match[1]), command }];
    });
  }
  async closeApp(key: AppKey, config: GuardConfig): Promise<void> {
    const info = await this.getAppInfo(key, config);
    if (info.installed) {
      const appName = path.basename(info.path, '.app');
      await safeRun('osascript', ['-e', `tell application "${appName}" to quit`], { timeout: 5000 });
      for (let index = 0; index < 10 && (await this.getProcesses(key, config)).length; index++) await delay(400);
    }
    const remaining = await this.getProcesses(key, config);
    await Promise.all(remaining.map(processInfo => safeRun('kill', ['-TERM', String(processInfo.pid)])));
  }
  async launchApp(key: AppKey, config: GuardConfig, args: string[]): Promise<number | null> {
    const info = await this.getAppInfo(key, config);
    if (!info.installed) throw new Error(info.error ?? `${info.name} 未安装`);
    await run('open', ['-na', info.path, '--args', ...args], { timeout: 8000 });
    return null;
  }
  private async activeService(): Promise<string> {
    const route = await safeRun('route', ['-n', 'get', 'default']);
    const device = route.stdout.match(/interface:\s*(\S+)/)?.[1];
    const services = await safeRun('networksetup', ['-listnetworkserviceorder']);
    if (device) {
      const blocks = services.stdout.split(/\n\n/);
      for (const block of blocks) {
        if (block.includes(`Device: ${device}`)) {
          const service = block.match(/^\(\d+\)\s+(.+)$/m)?.[1]?.trim();
          if (service) return service;
        }
      }
    }
    const wifi = services.stdout.match(/^\(\d+\)\s+(Wi-Fi|AirPort)$/m)?.[1];
    if (wifi) return wifi;
    throw new Error('无法识别当前网络服务，请在 macOS 网络设置中确认已连接网络。');
  }
  async getProxySettings(): Promise<SystemProxySettings> {
    const service = await this.activeService();
    const [web, secure, auto, bypass] = await Promise.all([
      safeRun('networksetup', ['-getwebproxy', service]), safeRun('networksetup', ['-getsecurewebproxy', service]),
      safeRun('networksetup', ['-getautoproxyurl', service]), safeRun('networksetup', ['-getproxybypassdomains', service]),
    ]);
    const enabled = proxyEnabled(web.stdout) || proxyEnabled(secure.stdout);
    const host = proxyValue(web.stdout, 'Server') || proxyValue(secure.stdout, 'Server');
    const port = proxyValue(web.stdout, 'Port') || proxyValue(secure.stdout, 'Port');
    const env: Record<string, string | null> = {};
    for (const name of envNames) env[name] = process.env[name] ?? null;
    return {
      service, proxyEnabled: enabled, proxyServer: host && port ? `${host}:${port}` : '',
      autoConfigUrl: parseAutoConfigUrl(auto.stdout), bypass: bypass.stdout.split(/\r?\n/).filter(Boolean), env,
    };
  }
  async applyProxy(proxyUrl: string, pacUrl: string | null, bypass: string[]): Promise<void> {
    const normalized = normalizeProxyUrl(proxyUrl);
    if (!normalized) throw new Error('只允许本机 HTTP 代理地址。');
    const url = new URL(normalized);
    const service = await this.activeService();
    await run('networksetup', ['-setwebproxy', service, url.hostname.replace(/^\[|\]$/g, ''), url.port]);
    await run('networksetup', ['-setsecurewebproxy', service, url.hostname.replace(/^\[|\]$/g, ''), url.port]);
    await run('networksetup', ['-setproxybypassdomains', service, ...bypass.filter(item => item !== '<local>')]);
    if (pacUrl) await run('networksetup', ['-setautoproxyurl', service, pacUrl]);
    else await run('networksetup', ['-setautoproxystate', service, 'off']);
  }
  async restoreProxy(settings: SystemProxySettings): Promise<void> {
    const service = settings.service ?? await this.activeService();
    if (settings.proxyEnabled && settings.proxyServer) {
      const normalized = normalizeProxyUrl(settings.proxyServer);
      if (normalized) {
        const url = new URL(normalized);
        const host = url.hostname.replace(/^\[|\]$/g, '');
        await run('networksetup', ['-setwebproxy', service, host, url.port]);
        await run('networksetup', ['-setsecurewebproxy', service, host, url.port]);
      }
    } else {
      await run('networksetup', ['-setwebproxystate', service, 'off']);
      await run('networksetup', ['-setsecurewebproxystate', service, 'off']);
    }
    if (settings.autoConfigUrl) await run('networksetup', ['-setautoproxyurl', service, settings.autoConfigUrl]);
    else await run('networksetup', ['-setautoproxystate', service, 'off']);
    await run('networksetup', ['-setproxybypassdomains', service, ...(settings.bypass.length ? settings.bypass : [''])]);
  }
  async setUserProxy(url: string | null, noProxy = 'localhost,127.0.0.1,::1'): Promise<void> {
    for (const name of envNames) {
      if (url) await safeRun('launchctl', ['setenv', name, url]);
      else await safeRun('launchctl', ['unsetenv', name]);
    }
    for (const name of ['NO_PROXY', 'no_proxy']) {
      if (url) await safeRun('launchctl', ['setenv', name, noProxy]);
      else await safeRun('launchctl', ['unsetenv', name]);
    }
  }
  async getLockStatus(guardEnabled: boolean): Promise<NetworkLockStatus> {
    return { mode: 'audit', enabled: guardEnabled, rules: 0, detail: guardEnabled ? '断线状态监测与直连连接审计已启用' : '可启用断线状态监测；支持手动审计非回环连接' };
  }
  async installLock(): Promise<void> { throw new Error('macOS 没有与 Windows 按程序防火墙等价的系统接口，请使用断线状态监测与直连审计。'); }
  async removeLock(): Promise<void> { /* macOS 审计模式无防火墙规则。 */ }
  async alignSystem(config: GuardConfig): Promise<void> {
    const timezone = config.expected.timezone;
    const helper = timezoneHelper();
    if (!helper) throw new Error('缺少时区修复组件 assets/bin/tm-autotz，请重新安装应用后再试。');
    const command = [
      `${shellQuote(helper)} off`,
      '/usr/bin/defaults write /Library/Preferences/com.apple.timezone.auto Active -bool false',
      `/usr/sbin/systemsetup -settimezone ${shellQuote(timezone)}`,
    ].join('; ').replace(/"/g, '\\"');
    await run('osascript', ['-e', `do shell script "${command}" with administrator privileges`], { timeout: 120000 });
    await run('defaults', ['write', '-g', 'AppleLocale', '-string', config.expected.locale.replace('-', '_')]);
    await run('defaults', ['write', '-g', 'AppleLanguages', '-array', config.expected.locale]);
    await delay(700);
    const actual = readSystemTimezone();
    if (actual !== timezone) throw new Error(`系统时区设置后仍为 ${actual}，未能对齐为 ${timezone}。请检查“系统设置 > 通用 > 日期与时间 > 时区”。`);
    if (await this.autoTimezoneEnabled()) throw new Error('“根据当前位置自动设置时区”未能关闭，系统可能会再次改回时区。');
  }
  async restoreSystem(backup: SystemBackup): Promise<void> {
    const helper = timezoneHelper();
    const lines = [`/usr/sbin/systemsetup -settimezone ${shellQuote(backup.timezone)}`];
    if (backup.autoTimezone === true || backup.autoTimezone === false) {
      const state = backup.autoTimezone ? 'on' : 'off';
      if (helper) lines.push(`${shellQuote(helper)} ${state}`);
      lines.push(`/usr/bin/defaults write /Library/Preferences/com.apple.timezone.auto Active -bool ${backup.autoTimezone ? 'true' : 'false'}`);
      if (!helper) lines.push('/usr/bin/killall timed 2>/dev/null || true');
    }
    const command = lines.join('; ').replace(/"/g, '\\"');
    await run('osascript', ['-e', `do shell script "${command}" with administrator privileges`], { timeout: 120000 });
    await run('defaults', ['write', '-g', 'AppleLocale', '-string', backup.culture.replace('-', '_')]);
  }
  async auditApp(key: AppKey, config: GuardConfig): Promise<string[]> {
    const processes = await this.getProcesses(key, config);
    const findings = new Set<string>();
    for (const processInfo of processes) {
      const result = await safeRun('lsof', ['-nP', '-iTCP', '-a', '-p', String(processInfo.pid)]);
      for (const line of result.stdout.split(/\r?\n/).slice(1)) {
        const remote = line.trim().split(/\s+/).at(-2) ?? '';
        const address = remote.split('->')[1] ?? '';
        if (address && !/^(127\.0\.0\.1|localhost|\[::1\]|::1)[:.]/i.test(address)) findings.add(line.trim());
      }
    }
    return [...findings];
  }
}
