import path from 'node:path';
import fs from 'node:fs';
import type { AppKey, GuardConfig, LocalAppInfo, LocalProcess, NetworkLockStatus, SystemBackup, SystemProxySettings, SystemStatus } from '../shared/types';
import type { PlatformAdapter } from './platform';
import { powershell, run, safeRun } from './process';
import { delay } from '../shared/utils';

const envNames = ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'http_proxy', 'https_proxy', 'all_proxy', 'no_proxy'];
const quote = (value: string): string => `'${value.replace(/'/g, "''")}'`;
const winApiType = `$src=@'
using System;
using System.Runtime.InteropServices;
public static class AIGuardWinInet {
  [DllImport("wininet.dll", SetLastError=true)] public static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength);
  [DllImport("user32.dll", SetLastError=true, CharSet=CharSet.Unicode)] public static extern IntPtr SendMessageTimeout(IntPtr hWnd, int Msg, UIntPtr wParam, string lParam, int fuFlags, uint uTimeout, out UIntPtr lpdwResult);
}
'@; if(-not ('AIGuardWinInet' -as [type])){Add-Type -TypeDefinition $src -ErrorAction Stop}`;
const broadcastEnv = `$res=[UIntPtr]::Zero; $null=[AIGuardWinInet]::SendMessageTimeout([IntPtr]0xffff,0x001a,[UIntPtr]::Zero,'Environment',2,2000,[ref]$res)`;

export class WindowsPlatform implements PlatformAdapter {
  readonly kind = 'win32' as const;
  private readonly appInfoCache = new Map<AppKey, { at: number; info: LocalAppInfo }>();
  async getSystemStatus(config: GuardConfig): Promise<SystemStatus> {
    const result = await powershell(`$tz=(Get-TimeZone).Id; $c=(Get-Culture).Name; $g=(Get-WinHomeLocation).GeoId; $s=(Get-Service tzautoupdate -ErrorAction SilentlyContinue).StartType; Write-Output "$tz|$c|$g|$s"`);
    const [timezone = '', culture = '', geo = '', auto = ''] = result.stdout.split('|');
    return { timezone, culture, geoId: Number(geo) || null, expectedTimezone: config.expected.windowsTimezone, expectedCulture: config.expected.locale, expectedGeoId: config.expected.geoId, autoTimezone: Boolean(auto) && auto !== 'Disabled' };
  }
  async getAppInfo(key: AppKey, config: GuardConfig): Promise<LocalAppInfo> {
    const cached = this.appInfoCache.get(key);
    if (cached && Date.now() - cached.at < 5 * 60_000) return cached.info;
    const app = config.apps[key];
    const script = `$p=Get-AppxPackage -Name ${quote(app.packageName)} -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1; if($p){$exe=Join-Path $p.InstallLocation ${quote(app.exeRelative)}; Write-Output ($p.Version.ToString()+'|'+$p.InstallLocation+'|'+$exe)}`;
    const result = await powershell(script, { allowNonZero: true });
    const info: LocalAppInfo = !result.stdout
      ? { key, name: app.displayName, installed: false, version: '', path: '', executablePath: '', error: `未找到 ${app.displayName}（${app.packageName}）` }
      : (() => {
        const [version = '', installPath = '', executablePath = ''] = result.stdout.split('|');
        return { key, name: app.displayName, installed: true, version, path: installPath, executablePath };
      })();
    if (info.installed) this.appInfoCache.set(key, { at: Date.now(), info });
    return info;
  }
  async getProcesses(key: AppKey, config: GuardConfig): Promise<LocalProcess[]> {
    const app = config.apps[key];
    const script = `Get-CimInstance Win32_Process -Filter "Name='${app.processName}.exe'" -ErrorAction SilentlyContinue | Where-Object {$_.ExecutablePath -like '*\\WindowsApps\\${app.packageName}_*'} | ForEach-Object {Write-Output ($_.ProcessId.ToString()+'|'+$_.CommandLine)}`;
    const result = await powershell(script, { allowNonZero: true });
    return result.stdout.split(/\r?\n/).flatMap(line => {
      const match = line.match(/^(\d+)\|(.*)$/);
      return match && !match[2].includes('--type=') ? [{ pid: Number(match[1]), command: match[2] }] : [];
    });
  }
  async closeApp(key: AppKey, config: GuardConfig): Promise<void> {
    const processes = await this.getProcesses(key, config);
    for (const item of processes) await safeRun('taskkill.exe', ['/PID', String(item.pid), '/T', '/F']);
    for (let index = 0; index < 15 && (await this.getProcesses(key, config)).length; index++) await delay(300);
  }
  async launchApp(key: AppKey, config: GuardConfig, args: string[]): Promise<number | null> {
    const info = await this.getAppInfo(key, config);
    if (!info.installed) throw new Error(info.error ?? `${info.name} 未安装`);
    const argString = args.map(value => value.includes(' ') ? `"${value.replace(/"/g, '\\"')}"` : value).join(' ');
    const script = `$src=@'
using System;
using System.Runtime.InteropServices;
[ComImport, Guid("2e941141-7f97-4756-ba1d-9decde894a3d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IApplicationActivationManager { [PreserveSig] int ActivateApplication([In] string id, [In] string args, [In] int options, [Out] out uint pid); [PreserveSig] int ActivateForFile([In] string id, [In] object items, [In] string verb, [Out] out uint pid); [PreserveSig] int ActivateForProtocol([In] string id, [In] object items, [Out] out uint pid); }
[ComImport, Guid("45BA127D-10A8-46EA-8AB7-56EA9078943C")] public class ApplicationActivationManager {}
'@; Add-Type -TypeDefinition $src -ErrorAction SilentlyContinue; $m=[IApplicationActivationManager](New-Object ApplicationActivationManager); [uint32]$pid=0; $hr=$m.ActivateApplication(${quote(config.apps[key].appId)},${quote(argString)},0,[ref]$pid); if($hr -ne 0){Start-Process -FilePath ${quote(info.executablePath)} -ArgumentList ${quote(argString)}} else {Write-Output $pid}`;
    const result = await powershell(script, { timeout: 20000 });
    return Number(result.stdout) || null;
  }
  async getProxySettings(): Promise<SystemProxySettings> {
    const script = `$p='HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings'; $v=Get-ItemProperty -Path $p; $names=@(${envNames.map(quote).join(',')}); foreach($n in $names){$e=[Environment]::GetEnvironmentVariable($n,'User'); Write-Output ('ENV|'+$n+'|'+$e)}; Write-Output ('PROXY|'+[int]$v.ProxyEnable+'|'+$v.ProxyServer+'|'+$v.AutoConfigUrl); Write-Output ('BYPASS|'+$v.ProxyOverride)`;
    const result = await powershell(script);
    const env: Record<string, string | null> = {};
    let proxyEnabled = false; let proxyServer = ''; let autoConfigUrl = ''; let bypass: string[] = [];
    for (const line of result.stdout.split(/\r?\n/)) {
      if (line.startsWith('ENV|')) { const [, name, value] = line.split('|'); env[name] = value || null; }
      else if (line.startsWith('PROXY|')) { const [, enabled, server, auto] = line.split('|'); proxyEnabled = enabled === '1'; proxyServer = server ?? ''; autoConfigUrl = auto ?? ''; }
      else if (line.startsWith('BYPASS|')) bypass = line.slice(7).split(';').filter(Boolean);
    }
    return { proxyEnabled, proxyServer, autoConfigUrl, bypass, env };
  }
  private envScript(entries: Array<[string, string | null]>): string {
    const steps = entries.map(([name, value]) => {
      const key = quote(name);
      return value
        ? `$cur=(Get-Item $ep -ErrorAction SilentlyContinue).GetValue(${key},$null); if($cur -cne ${quote(value)}){Set-ItemProperty -Path $ep -Name ${key} -Value ${quote(value)} -Type String; $changed=$true}`
        : `if($null -ne (Get-Item $ep -ErrorAction SilentlyContinue).GetValue(${key},$null)){Remove-ItemProperty -Path $ep -Name ${key} -ErrorAction SilentlyContinue; $changed=$true}`;
    });
    return `$ep='HKCU:\\Environment'; $changed=$false; ${steps.join('; ')}; if($changed){${winApiType}; ${broadcastEnv}}`;
  }
  async setUserProxy(url: string | null, noProxy = 'localhost,127.0.0.1,::1'): Promise<void> {
    await powershell(this.envScript(envNames.map(name => [name, name.toLowerCase() === 'no_proxy' && url ? noProxy : url])), { timeout: 30000 });
  }
  async getLockStatus(guardEnabled: boolean): Promise<NetworkLockStatus> {
    const result = await powershell(`@(Get-NetFirewallRule -DisplayName 'AI Guard - *' -ErrorAction SilentlyContinue).Count`, { allowNonZero: true });
    const rules = Number(result.stdout) || 0;
    return { mode: 'firewall', enabled: rules > 0, rules, detail: rules ? `${rules} 条按程序出站阻断规则${guardEnabled ? '，断线状态监测同时运行' : ''}` : '未安装（可选，默认无需开启）' };
  }
  private async elevated(script: string): Promise<void> {
    const encoded = Buffer.from(script, 'utf16le').toString('base64');
    await powershell(`$p=Start-Process powershell.exe -Verb RunAs -Wait -PassThru -ArgumentList '-NoProfile','-EncodedCommand','${encoded}'; if($p.ExitCode -ne 0){throw "提权操作失败，退出码 $($p.ExitCode)"}`, { timeout: 120000 });
  }
  async installLock(config: GuardConfig): Promise<void> {
    const targets: Array<[string, string]> = [];
    for (const key of ['claude', 'codex'] as AppKey[]) {
      const info = await this.getAppInfo(key, config);
      if (info.installed) {
      targets.push([key === 'claude' ? 'Claude' : 'Codex', info.executablePath]);
      if (key === 'codex') {
        const backend = path.join(info.path, 'app', 'resources', 'codex.exe');
        if (fs.existsSync(backend)) targets.push(['CodexBackend', backend]);
      }
    }
    }
    if (!targets.length) throw new Error('没有找到可加锁的 Claude / Codex 应用。');
    const commands = targets.map(([name, executable]) => `$n='AI Guard - ${name}'; New-NetFirewallRule -DisplayName "$n - IPv4" -Direction Outbound -Program ${quote(executable)} -Action Block -RemoteAddress @('0.0.0.0-126.255.255.255','128.0.0.0-255.255.255.255') -Profile Any -Enabled True | Out-Null; New-NetFirewallRule -DisplayName "$n - IPv6" -Direction Outbound -Program ${quote(executable)} -Action Block -RemoteAddress @('2000::/3','fc00::/7','fe80::/10') -Profile Any -Enabled True | Out-Null`);
    await this.elevated(`Get-NetFirewallRule -DisplayName 'AI Guard - *' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue; ${commands.join('; ')}`);
  }
  async removeLock(): Promise<void> { await this.elevated(`Get-NetFirewallRule -DisplayName 'AI Guard - *' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue`); }
  async alignSystem(config: GuardConfig): Promise<void> {
    await this.elevated(`$svc=Get-Service tzautoupdate -ErrorAction SilentlyContinue; if($svc){Stop-Service tzautoupdate -Force -ErrorAction SilentlyContinue; Set-Service tzautoupdate -StartupType Disabled -ErrorAction SilentlyContinue}; Set-TimeZone -Id ${quote(config.expected.windowsTimezone)}; Set-Culture ${quote(config.expected.locale)}; Set-WinHomeLocation -GeoId ${config.expected.geoId}; if((Get-TimeZone).Id -ne ${quote(config.expected.windowsTimezone)}){throw '系统时区未能对齐'}`);
  }
  async restoreSystem(backup: SystemBackup): Promise<void> {
    const service = backup.autoTimezone === true
      ? `if(Get-Service tzautoupdate -ErrorAction SilentlyContinue){Set-Service tzautoupdate -StartupType Automatic; Start-Service tzautoupdate -ErrorAction SilentlyContinue}`
      : backup.autoTimezone === false
        ? `if(Get-Service tzautoupdate -ErrorAction SilentlyContinue){Stop-Service tzautoupdate -Force -ErrorAction SilentlyContinue; Set-Service tzautoupdate -StartupType Disabled}`
        : '';
    await this.elevated(`Set-TimeZone -Id ${quote(backup.timezone)}; Set-Culture ${quote(backup.culture)}; ${backup.geoId ? `Set-WinHomeLocation -GeoId ${backup.geoId}` : ''}; ${service}`);
  }
  async auditApp(key: AppKey, config: GuardConfig): Promise<string[]> {
    const processes = await this.getProcesses(key, config);
    if (!processes.length) return [];
    const ids = processes.map(item => item.pid).join(',');
    const result = await powershell(`Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object {$_.OwningProcess -in @(${ids}) -and $_.RemoteAddress -notin @('127.0.0.1','::1','0.0.0.0','::')} | ForEach-Object {Write-Output ($_.OwningProcess.ToString()+'|'+$_.RemoteAddress+'|'+$_.RemotePort)}`, { allowNonZero: true });
    return result.stdout.split(/\r?\n/).filter(Boolean);
  }
}
