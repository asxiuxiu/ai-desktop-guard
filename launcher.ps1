#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('menu', 'launch', 'doctor', 'status', 'align', 'restore', 'lock-install', 'lock-remove', 'trust-ip', 'trust-region', 'route-enable', 'route-disable', 'route-add', 'route-remove', 'route-test', 'proxy-save', 'proxy-ensure', 'proxy-status', 'proxy-restore', 'proxy-watch-install', 'proxy-watch-remove', 'relay', 'watchdog', 'kill-switch-install', 'kill-switch-remove', 'kill-switch-status', 'github-optimize', 'github-test', 'github-restore', 'logs', 'install-shortcuts', 'open-config')]
    [string]$Action = 'menu',

    [ValidateSet('claude', 'codex')]
    [string]$App,

    [switch]$AcceptNewIp,
    [switch]$AcceptNewRegion,
    [switch]$AllowSystemMismatch,
    [switch]$NonInteractive,
    [switch]$PauseOnExit,
    [switch]$Force,
    [switch]$CloseRunning,
    [string]$StatusFile,
    [string]$Domain,
    [string]$ProxyUrl,
    [int]$MaxAge = 0,
    [switch]$EnsureProxy
)

$ErrorActionPreference = 'Stop'

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigPath = Join-Path $ScriptRoot 'config.json'
$StateDir = Join-Path $ScriptRoot 'state'
$LogDir = Join-Path $ScriptRoot 'logs'
$StatePath = Join-Path $StateDir 'state.json'
$BackupPath = Join-Path $StateDir 'system-backup.json'
$RoutingBackupPath = Join-Path $StateDir 'routing-backup.json'
$RouteTestPath = Join-Path $StateDir 'route-test.json'
$LogPath = Join-Path $LogDir 'guard.jsonl'
$Curl = Join-Path $env:SystemRoot 'System32\curl.exe'
$script:Config = $null

try {
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $OutputEncoding = [Text.Encoding]::UTF8
} catch { }

try {
    $Host.UI.RawUI.WindowTitle = 'AI 环境守卫 - Claude / Codex'
} catch { }

# ---------------------------------------------------------------------------
# 基础输出
# ---------------------------------------------------------------------------

function Show-Banner {
    try { Clear-Host } catch { }
    Write-Host '============================================================' -ForegroundColor DarkCyan
    Write-Host '  AI 环境守卫  ·  Claude / Codex 桌面端' -ForegroundColor Cyan
    Write-Host '  地区一致 · 智能分流 · DNS 校验 · 时区对齐 · WebRTC 防泄漏' -ForegroundColor DarkGray
    Write-Host '============================================================' -ForegroundColor DarkCyan
    Write-Host ''
}

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host ("== {0} ==" -f $Text) -ForegroundColor Cyan
}

function Write-CheckLine {
    param([string]$Status, [string]$Name, [string]$Detail)
    $color = switch ($Status) {
        'PASS' { 'Green' }
        'WARN' { 'Yellow' }
        'FAIL' { 'Red' }
        default { 'DarkGray' }
    }
    Write-Host ("  [{0}] {1}" -f $Status, $Name) -ForegroundColor $color
    if ($Detail) {
        Write-Host ("        {0}" -f $Detail) -ForegroundColor DarkGray
    }
}

function Write-Preflight {
    param($Result)
    foreach ($c in $Result.Checks) {
        Write-CheckLine -Status $c.Status -Name $c.Name -Detail $c.Detail
    }
}

# ---------------------------------------------------------------------------
# 配置 / 状态 / 日志
# ---------------------------------------------------------------------------

function Initialize-Dirs {
    foreach ($d in @($StateDir, $LogDir)) {
        if (-not (Test-Path $d)) {
            New-Item -ItemType Directory -Force -Path $d | Out-Null
        }
    }
}

function Get-Config {
    if (-not (Test-Path $ConfigPath)) {
        throw "配置文件不存在：$ConfigPath"
    }
    $raw = [IO.File]::ReadAllText($ConfigPath, [Text.Encoding]::UTF8)
    return ($raw | ConvertFrom-Json)
}

function Get-State {
    $state = @{
        trustedIps   = @{}
        lastVersions = @{}
    }
    if (Test-Path $StatePath) {
        try {
            $obj = [IO.File]::ReadAllText($StatePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($obj.trustedIps) {
                foreach ($p in $obj.trustedIps.PSObject.Properties) {
                    $state.trustedIps[$p.Name] = $p.Value
                }
            }
            if ($obj.lastVersions) {
                foreach ($p in $obj.lastVersions.PSObject.Properties) {
                    $state.lastVersions[$p.Name] = $p.Value
                }
            }
        } catch { }
    }
    return $state
}

function Save-State {
    param($State)
    $json = $State | ConvertTo-Json -Depth 10
    [IO.File]::WriteAllText($StatePath, $json, (New-Object Text.UTF8Encoding $false))
}

function Write-Log {
    param([string]$Event, [hashtable]$Data)
    try {
        $entry = [ordered]@{
            ts    = (Get-Date).ToString('o')
            event = $Event
        }
        if ($Data) {
            foreach ($k in $Data.Keys) {
                $entry[$k] = $Data[$k]
            }
        }
        $line = $entry | ConvertTo-Json -Compress -Depth 8
        [IO.File]::AppendAllText($LogPath, $line + "`n", (New-Object Text.UTF8Encoding $false))
    } catch { }
}

# ---------------------------------------------------------------------------
# 通用检测
# ---------------------------------------------------------------------------

function Test-TcpPort {
    param(
        [string]$HostName,
        [int]$Port,
        [int]$TimeoutMs = 1500
    )
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            return $false
        }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Get-InternetSettings {
    $path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $p = Get-ItemProperty -Path $path -ErrorAction SilentlyContinue
    return [pscustomobject]@{
        Path          = $path
        ProxyEnable   = [int]$p.ProxyEnable
        ProxyServer   = [string]$p.ProxyServer
        ProxyOverride = [string]$p.ProxyOverride
        AutoConfigUrl = [string]$p.AutoConfigURL
    }
}

function Save-Config {
    param($Config)
    $json = $Config | ConvertTo-Json -Depth 10
    [IO.File]::WriteAllText($ConfigPath, $json, (New-Object Text.UTF8Encoding $false))
    $script:Config = $Config
}

function ConvertTo-ProxyUrl {
    param([string]$Value)
    if (-not $Value) { return $null }
    $server = $Value.Trim()
    if ($server.Contains(';')) {
        $parts = @($server -split ';' | Where-Object { $_ })
        $preferred = $parts | Where-Object { $_ -match '^https=' } | Select-Object -First 1
        if (-not $preferred) { $preferred = $parts | Where-Object { $_ -match '^http=' } | Select-Object -First 1 }
        if ($preferred) { $server = ($preferred -replace '^https?=', '') } else { $server = $parts[0] }
    }
    if ($server -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') { $server = 'http://' + $server }
    try {
        $uri = [Uri]$server
        if (-not $uri.Host -or $uri.Port -le 0) { return $null }
        return $uri.AbsoluteUri.TrimEnd('/')
    } catch { return $null }
}

function Resolve-ProxyUrl {
    $configured = ConvertTo-ProxyUrl $script:Config.proxy.url
    $system = ConvertTo-ProxyUrl (Get-InternetSettings).ProxyServer
    foreach ($candidate in @($configured, $system)) {
        if (-not $candidate) { continue }
        $uri = [Uri]$candidate
        if (Test-TcpPort -HostName $uri.Host -Port $uri.Port -TimeoutMs 900) { return $candidate }
    }
    return $configured
}

function Update-ProxyNotifications {
    if (-not ('WinInet' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class WinInet {
    [DllImport("wininet.dll", SetLastError=true)]
    public static extern bool InternetSetOption(IntPtr hInternet, int option, IntPtr buffer, int length);
    public static void Refresh() {
        InternetSetOption(IntPtr.Zero, 39, IntPtr.Zero, 0);
        InternetSetOption(IntPtr.Zero, 37, IntPtr.Zero, 0);
    }
}
"@
    }
    [WinInet]::Refresh()
}

function Normalize-Domain {
    param([string]$Value)
    if (-not $Value) { throw '请输入域名。' }
    $hostName = $Value.Trim().ToLowerInvariant()
    if ($hostName -match '^[a-z]+://') {
        try { $hostName = ([Uri]$hostName).IdnHost } catch { throw '域名格式不正确。' }
    }
    $hostName = $hostName.Trim().TrimEnd('.').TrimStart('*.').TrimStart('.')
    if ($hostName -notmatch '^(?=.{1,253}$)([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$') {
        throw '请输入有效域名，例如 kimi.com，不要带路径。'
    }
    return $hostName
}

function Get-RuleFileDomains {
    param([string]$Name)
    $path = Join-Path $ScriptRoot ('rules\' + $Name)
    if (-not (Test-Path $path)) { return @() }
    return @([IO.File]::ReadAllLines($path, [Text.Encoding]::UTF8) | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ -and -not $_.StartsWith('#') } | Sort-Object -Unique)
}

function Get-DirectSuffixes {
    if ($null -eq $script:DirectSuffixesCache) { $script:DirectSuffixesCache = @(Get-RuleFileDomains 'cn-suffixes.txt') }
    return $script:DirectSuffixesCache
}
function Get-ProxyDomains {
    if ($null -eq $script:ProxyDomainsCache) { $script:ProxyDomainsCache = @(Get-RuleFileDomains 'proxy.txt') }
    return $script:ProxyDomainsCache
}

function Get-DirectDomains {
    $key = (@($script:Config.routing.directDomains) + '|' + @($script:Config.routing.customDomains)) -join ','
    if ($script:DirectDomainsCacheKey -eq $key -and $script:DirectDomainsCache) { return $script:DirectDomainsCache }
    $domains = @(Get-RuleFileDomains 'cn-direct.txt')
    if ($script:Config.routing) {
        $domains += @($script:Config.routing.directDomains)
        $domains += @($script:Config.routing.customDomains)
    }
    $proxySet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($item in @(Get-ProxyDomains)) { [void]$proxySet.Add($item) }
    $result = @($domains | Where-Object { $_ -and -not $proxySet.Contains($_) } | ForEach-Object { Normalize-Domain $_ } | Sort-Object -Unique)
    $script:DirectDomainsCacheKey = $key
    $script:DirectDomainsCache = $result
    return $result
}

function Get-AppBypassRules {
    $core = @($script:Config.routing.directDomains) + @($script:Config.routing.customDomains)
    $rules = @(Expand-BypassDomains @($core | Where-Object { $_ }))
    foreach ($suffix in @(Get-DirectSuffixes)) { $rules += '*.' + $suffix }
    return @($rules | Sort-Object -Unique)
}

function Get-SystemBypassRules {
    $rules = @(Get-AppBypassRules)
    if (($rules -join ';').Length -gt 1800) {
        $rules = @(Expand-BypassDomains @($script:Config.routing.directDomains)) + @('*.cn')
    }
    return @($rules | Sort-Object -Unique)
}

function Get-NoProxyRules {
    $domains = @()
    if ($script:Config.routing) {
        $domains += @($script:Config.routing.directDomains)
        $domains += @($script:Config.routing.customDomains)
    }
    $rules = @('localhost', '127.0.0.1', '::1') + @($domains | Where-Object { $_ })
    foreach ($suffix in @(Get-DirectSuffixes)) { $rules += '.' + $suffix }
    return @($rules | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } | Sort-Object -Unique)
}

function Expand-BypassDomains {
    param([string[]]$Domains)
    $items = @('localhost', '127.0.0.1', '::1', '<local>')
    foreach ($domain in $Domains) {
        $items += $domain
        $items += ('*.' + $domain)
    }
    return @($items | Sort-Object -Unique)
}

function Get-RegionKey {
    param($Ip)
    if (-not $Ip) { return '' }
    if ($Ip.Region) { return ('{0}|{1}' -f $Ip.Country, $Ip.Region) }
    return [string]$Ip.Country
}

function Get-RegionName {
    param($Ip)
    if (-not $Ip) { return '未知地区' }
    if ($Ip.Region) { return ('{0}, {1}' -f $Ip.Region, $Ip.Country) }
    return [string]$Ip.Country
}

function Get-PacUrl {
    $port = 15238
    if ($script:Config.routing.pacPort) { $port = [int]$script:Config.routing.pacPort }
    return "http://127.0.0.1:$port/proxy.pac"
}

function Write-PacFile {
    $proxy = [Uri](Resolve-ProxyUrl)
    $direct = @(Get-DirectDomains)
    $suffixes = @(Get-DirectSuffixes)
    $proxied = @(Get-ProxyDomains)
    $directJson = ConvertTo-Json -InputObject $direct -Compress
    $suffixJson = ConvertTo-Json -InputObject $suffixes -Compress
    $proxyJson = ConvertTo-Json -InputObject $proxied -Compress
    $content = @"
var directRules = $directJson;
var suffixRules = $suffixJson;
var proxyRules = $proxyJson;
var directMap = Object.create(null);
var proxyMap = Object.create(null);
function index(map, rules) { for (var i = 0; i < rules.length; i++) map[rules[i]] = true; }
index(directMap, directRules);
index(directMap, suffixRules);
index(proxyMap, proxyRules);
function matches(map, host) {
  var labels = host.split('.');
  for (var i = 0; i < labels.length; i++) {
    if (map[labels.slice(i).join('.')] === true) return true;
  }
  return false;
}
function FindProxyForURL(url, host) {
  host = host.toLowerCase().replace(/\.$/, '');
  if (isPlainHostName(host) || host === 'localhost' || host === '127.0.0.1' || host === '::1') return 'DIRECT';
  if (matches(proxyMap, host)) return 'PROXY $($proxy.Host):$($proxy.Port)';
  if (matches(directMap, host)) return 'DIRECT';
  return 'PROXY $($proxy.Host):$($proxy.Port)';
}
"@
    $path = Join-Path $StateDir 'aiguard.pac'
    [IO.File]::WriteAllText($path, $content, (New-Object Text.UTF8Encoding $false))
}

function Test-PacHealth {
    $port = [int]$script:Config.routing.pacPort
    $response = Invoke-CurlText -Url "http://127.0.0.1:$port/health" -Direct -TimeoutSec 3
    return $response -eq 'ok'
}

function Start-PacServer {
    if (Test-PacHealth) { return }
    $server = Join-Path $ScriptRoot 'modules\PacServer.ps1'
    $port = [int]$script:Config.routing.pacPort
    $args = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -RootDir "{1}" -Port {2}' -f $server, $ScriptRoot, $port
    Start-Process powershell.exe -ArgumentList $args -WindowStyle Hidden | Out-Null
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 250
        if (Test-PacHealth) { return }
    }
    throw "本机 PAC 服务未能启动（127.0.0.1:$port）。请检查端口是否被占用。"
}

function Stop-PacServer {
    $pidPath = Join-Path $StateDir 'pac-server.json'
    if (Test-Path $pidPath) {
        try {
            $server = [IO.File]::ReadAllText($pidPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $process = Get-CimInstance Win32_Process -Filter "ProcessId=$($server.pid)" -ErrorAction SilentlyContinue
            if ($process -and $process.CommandLine -like '*PacServer.ps1*') { Stop-Process -Id $server.pid -Force -ErrorAction SilentlyContinue }
        } catch { }
        Remove-Item $pidPath -Force -ErrorAction SilentlyContinue
    }
}

function Get-RoutingBackup {
    if (-not (Test-Path $RoutingBackupPath)) { return $null }
    try { return ([IO.File]::ReadAllText($RoutingBackupPath, [Text.Encoding]::UTF8) | ConvertFrom-Json) } catch { return $null }
}

function Get-RoutingStatus {
    $settings = Get-InternetSettings
    $backup = Get-RoutingBackup
    $active = $backup -and [bool]$backup.active
    $domains = @(Get-DirectDomains)
    $currentRules = @($settings.ProxyOverride -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $missing = @()
    if ($active) {
        foreach ($rule in @(Get-SystemBypassRules)) {
            if ($currentRules -notcontains $rule) { $missing += $rule }
        }
    }
    $proxyUrl = Resolve-ProxyUrl
    $proxyUri = if ($proxyUrl) { [Uri]$proxyUrl } else { $null }
    $proxyOk = $false
    if ($proxyUri) { $proxyOk = Test-TcpPort -HostName $proxyUri.Host -Port $proxyUri.Port -TimeoutMs 1200 }
    $veee = @(Get-Process -Name 'Veee' -ErrorAction SilentlyContinue)
    $lastTest = $null
    if (Test-Path $RouteTestPath) {
        try { $lastTest = [IO.File]::ReadAllText($RouteTestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
    }
    $pacOk = $false
    if ($active -and $settings.AutoConfigUrl -eq (Get-PacUrl)) { $pacOk = Test-PacHealth }
    return [pscustomobject]@{
        Enabled          = [bool]$active
        Effective        = [bool]($active -and $missing.Count -eq 0 -and $pacOk)
        PacUrl           = Get-PacUrl
        PacOk            = $pacOk
        MissingRules     = $missing.Count
        Domains          = $domains
        Suffixes         = @(Get-DirectSuffixes)
        ProxyDomains     = @(Get-ProxyDomains)
        BuiltInDomains   = @($script:Config.routing.directDomains)
        CustomDomains    = @($script:Config.routing.customDomains)
        ProxyUrl         = $proxyUrl
        ConfiguredUrl    = [string]$script:Config.proxy.url
        SocksUrl         = [string]$script:Config.proxy.socksUrl
        ProxyOk          = $proxyOk
        VeeeRunning      = ($veee.Count -gt 0)
        VeeeProcesses    = $veee.Count
        SystemProxy      = $settings.ProxyServer
        SystemProxyOn    = ($settings.ProxyEnable -eq 1)
        AutoConfigUrl    = $settings.AutoConfigUrl
        BypassCount      = $currentRules.Count
        LastTest         = $lastTest
    }
}

function Enable-Routing {
    $settings = Get-InternetSettings
    $backup = Get-RoutingBackup
    if (-not $backup -or -not $backup.active) {
        $backup = [pscustomobject]@{
            active             = $true
            capturedAt         = (Get-Date).ToString('o')
            originalBypass     = $settings.ProxyOverride
            originalNoProxy    = [Environment]::GetEnvironmentVariable('NO_PROXY', 'User')
            originalNoProxyLow = [Environment]::GetEnvironmentVariable('no_proxy', 'User')
            originalAutoConfig = $settings.AutoConfigUrl
        }
    }
    if (-not $backup.PSObject.Properties['originalAutoConfig']) {
        $backup | Add-Member -NotePropertyName originalAutoConfig -NotePropertyValue $settings.AutoConfigUrl
    }
    Write-PacFile
    Start-PacServer
    $domains = @(Get-DirectDomains)
    $rules = @($settings.ProxyOverride -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($backup.active -and $backup.managedRules) {
        $managed = @($backup.managedRules)
        $rules = @($rules | Where-Object { $managed -notcontains $_ })
    }
    $newManaged = @(Get-SystemBypassRules)
    $rules += $newManaged
    $rules = @($rules | Sort-Object -Unique)
    $proxyUrl = ConvertTo-ProxyUrl $script:Config.proxy.url
    if (-not $proxyUrl) { throw '代理地址无效。' }
    $proxyUri = [Uri]$proxyUrl
    Set-ItemProperty -Path $settings.Path -Name ProxyEnable -Value 1 -Type DWord
    Set-ItemProperty -Path $settings.Path -Name ProxyServer -Value ('{0}:{1}' -f $proxyUri.Host, $proxyUri.Port)
    Set-ItemProperty -Path $settings.Path -Name ProxyOverride -Value ($rules -join ';')
    Set-ItemProperty -Path $settings.Path -Name AutoConfigURL -Value (Get-PacUrl)
    $noProxyRules = @(Get-NoProxyRules)
    if (($noProxyRules -join ',').Length -gt 30000) {
        $noProxyRules = @('localhost', '127.0.0.1', '::1') + @($script:Config.routing.directDomains) + @($script:Config.routing.customDomains)
        foreach ($suffix in @(Get-DirectSuffixes)) { $noProxyRules += '.' + $suffix }
        Write-Log 'route-noproxy-compact' @{ reason = 'Windows environment variable length limit' }
    }
    $noProxyBase = [Environment]::GetEnvironmentVariable('NO_PROXY', 'User')
    if ($backup.active -and $null -ne $backup.originalNoProxy) { $noProxyBase = [string]$backup.originalNoProxy }
    $noProxy = @(([string]$noProxyBase -split ',') + $noProxyRules | Where-Object { $_ } | ForEach-Object { $_.Trim() } | Sort-Object -Unique)
    $noProxyText = $noProxy -join ','
    if (Get-Command Set-FailoverUserEnvironment -ErrorAction SilentlyContinue) {
        Set-FailoverUserEnvironment -Values @{ NO_PROXY = $noProxyText }
    } else {
        [Environment]::SetEnvironmentVariable('NO_PROXY', $noProxyText, 'User')
    }
    $backup.active = $true
    $backup | Add-Member -NotePropertyName managedRules -NotePropertyValue $newManaged -Force
    [IO.File]::WriteAllText($RoutingBackupPath, ($backup | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false))
    Update-ProxyNotifications
    Write-Log 'route-enable' @{ domains = $domains.Count; suffixes = @(Get-DirectSuffixes).Count; proxyDomains = @(Get-ProxyDomains).Count; proxy = $proxyUrl }
}

function Disable-Routing {
    $backup = Get-RoutingBackup
    if (-not $backup) { return }
    $settings = Get-InternetSettings
    Set-ItemProperty -Path $settings.Path -Name ProxyOverride -Value ([string]$backup.originalBypass)
    if ($backup.originalAutoConfig) { Set-ItemProperty -Path $settings.Path -Name AutoConfigURL -Value ([string]$backup.originalAutoConfig) }
    else { Remove-ItemProperty -Path $settings.Path -Name AutoConfigURL -ErrorAction SilentlyContinue }
    if (Get-Command Set-FailoverUserEnvironment -ErrorAction SilentlyContinue) {
        Set-FailoverUserEnvironment -Values @{ NO_PROXY = ($backup.originalNoProxy -as [string]) }
    } else {
        [Environment]::SetEnvironmentVariable('NO_PROXY', $backup.originalNoProxy, 'User')
    }
    $backup.active = $false
    $backup | Add-Member -NotePropertyName disabledAt -NotePropertyValue (Get-Date).ToString('o') -Force
    [IO.File]::WriteAllText($RoutingBackupPath, ($backup | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false))
    Stop-PacServer
    Update-ProxyNotifications
    Write-Log 'route-disable' @{ restored = $true }
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-Elevated {
    param([string]$ActionName)
    if ($NonInteractive) {
        Write-Host '需要管理员权限，但当前是非交互模式。' -ForegroundColor Red
        return 5
    }
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Action {1} -NonInteractive' -f $PSCommandPath, $ActionName
    try {
        $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -Verb RunAs -Wait -PassThru
        return $p.ExitCode
    } catch {
        Write-Host ("无法提权：{0}" -f $_.Exception.Message) -ForegroundColor Red
        return 5
    }
}

function Invoke-CurlText {
    param(
        [string]$Url,
        [string]$Proxy,
        [switch]$Direct,
        [switch]$Follow,
        [switch]$HeadersOnly,
        [int]$TimeoutSec = 10,
        [int]$ConnectTimeoutSec = 6
    )
    if (-not (Test-Path $script:Curl)) {
        throw "curl.exe 不存在：$script:Curl"
    }
    $curlArgs = @('-sS', '--ssl-no-revoke', '--connect-timeout', "$ConnectTimeoutSec", '--max-time', "$TimeoutSec")
    if ($Follow) { $curlArgs += '-L' }
    if ($HeadersOnly) { $curlArgs += '-I' }
    if ($Direct) {
        $curlArgs += @('--noproxy', '*')
    } else {
        $curlArgs += @('--proxy', $Proxy)
    }
    $curlArgs += $Url
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $script:Curl @curlArgs 2>$null
        $curlExit = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    if ($curlExit -ne 0) { return $null }
    if ($out -is [array]) {
        return ($out -join "`n")
    }
    return [string]$out
}

function ConvertTo-CurlArgument {
    param([string]$Value)
    if ($Value -notmatch '[\s"]') { return $Value }
    return '"' + ($Value -replace '"', '\"') + '"'
}

function Invoke-CurlBatch {
    param([object[]]$Requests)
    $pending = New-Object System.Collections.ArrayList
    foreach ($req in $Requests) {
        $timeout = if ($req.TimeoutSec) { [int]$req.TimeoutSec } else { 10 }
        $connect = if ($req.ConnectTimeoutSec) { [int]$req.ConnectTimeoutSec } else { 6 }
        $curlArgs = @('-sS', '--ssl-no-revoke', '--connect-timeout', "$connect", '--max-time', "$timeout")
        if ($req.Follow) { $curlArgs += '-L' }
        if ($req.HeadersOnly) { $curlArgs += '-I' }
        if ($req.Direct) { $curlArgs += @('--noproxy', '*') }
        elseif ($req.Proxy) { $curlArgs += @('--proxy', $req.Proxy) }
        $curlArgs += $req.Url
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $script:Curl
        $psi.Arguments = (@($curlArgs | ForEach-Object { ConvertTo-CurlArgument ([string]$_) }) -join ' ')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
        try {
            $process = [System.Diagnostics.Process]::Start($psi)
            [void]$pending.Add([pscustomobject]@{
                Id      = [string]$req.Id
                Process = $process
                Output  = $process.StandardOutput.ReadToEndAsync()
                WaitMs  = ($timeout + 3) * 1000
            })
        } catch { }
    }
    $result = @{}
    foreach ($item in $pending) {
        try {
            if (-not $item.Process.WaitForExit($item.WaitMs)) {
                try { $item.Process.Kill() } catch { }
            }
            $result[$item.Id] = $item.Output.GetAwaiter().GetResult()
        } catch {
            $result[$item.Id] = $null
        } finally {
            try { $item.Process.Dispose() } catch { }
        }
    }
    return $result
}

function Start-CurlRequest {
    param(
        [string]$Url,
        [string]$Proxy,
        [switch]$Direct,
        [switch]$Follow,
        [switch]$HeadersOnly,
        [string]$Tag = '',
        [int]$TimeoutSec = 9,
        [int]$ConnectTimeoutSec = 6
    )
    $curlArgs = @('-sS', '--ssl-no-revoke', '--connect-timeout', "$ConnectTimeoutSec", '--max-time', "$TimeoutSec")
    if ($Follow) { $curlArgs += '-L' }
    if ($HeadersOnly) { $curlArgs += '-I' }
    if ($Direct) { $curlArgs += @('--noproxy', '*') }
    elseif ($Proxy) { $curlArgs += @('--proxy', $Proxy) }
    $curlArgs += $Url
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Curl
    $psi.Arguments = (@($curlArgs | ForEach-Object { ConvertTo-CurlArgument ([string]$_) }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $process = [System.Diagnostics.Process]::Start($psi)
    [void]$process.StandardError.ReadToEndAsync()
    return [pscustomobject]@{
        Tag     = $Tag
        Process = $process
        Output  = $process.StandardOutput.ReadToEndAsync()
    }
}

function Read-CurlRequest {
    param($Request)
    try {
        return $Request.Output.GetAwaiter().GetResult()
    } catch {
        return $null
    }
}

function Stop-CurlRequest {
    param($Request)
    try {
        if (-not $Request.Process.HasExited) { $Request.Process.Kill() }
    } catch { }
    try { $Request.Process.Dispose() } catch { }
}

function Get-IpEndpoints {
    return @(
        [pscustomobject]@{ Source = 'ipwho'; Url = 'https://ipwho.is/' },
        [pscustomobject]@{ Source = 'ipapi'; Url = 'https://ipapi.co/json/' },
        [pscustomobject]@{ Source = 'ipinfo'; Url = 'https://ipinfo.io/json' }
    )
}

function ConvertFrom-IpResponse {
    param([string]$Source, [string]$Raw)
    if (-not $Raw) { return $null }
    try { $j = $Raw | ConvertFrom-Json } catch { return $null }
    switch ($Source) {
        'ipinfo' {
            if ($j.ip -and $j.country) {
                return [pscustomobject]@{
                    Ip          = $j.ip
                    Country     = $j.country
                    CountryName = $j.country
                    City        = $j.city
                    Region      = $j.region
                    Timezone    = $j.timezone
                    Org         = $j.org
                    Source      = 'ipinfo'
                }
            }
        }
        'ipwho' {
            if ($j.success -and $j.ip) {
                return [pscustomobject]@{
                    Ip          = $j.ip
                    Country     = $j.country_code
                    CountryName = $j.country
                    City        = $j.city
                    Region      = $j.region
                    Timezone    = $j.timezone.id
                    Org         = $j.connection.isp
                    Source      = 'ipwho'
                }
            }
        }
        'ipapi' {
            if ($j.ip) {
                return [pscustomobject]@{
                    Ip          = $j.ip
                    Country     = $j.country_code
                    CountryName = $j.country_name
                    City        = $j.city
                    Region      = $j.region
                    Timezone    = $j.timezone
                    Org         = $j.org
                    Source      = 'ipapi'
                }
            }
        }
    }
    return $null
}

function Get-IpInfo {
    param([string]$Proxy, [switch]$Direct, [string]$Preferred)

    $endpoints = @(Get-IpEndpoints)
    if ($Preferred) {
        $endpoints = @($endpoints | Where-Object { $_.Source -eq $Preferred }) + @($endpoints | Where-Object { $_.Source -ne $Preferred })
    }
    foreach ($endpoint in $endpoints) {
        $raw = Invoke-CurlText -Url $endpoint.Url -Proxy $Proxy -Direct:$Direct -TimeoutSec 9 -ConnectTimeoutSec 6
        $parsed = ConvertFrom-IpResponse -Source $endpoint.Source -Raw $raw
        if ($parsed) { return $parsed }
    }
    return $null
}

function ConvertFrom-FraudResponses {
    param([string]$Scamalytics, [string]$IpApiRaw)
    $result = [pscustomobject]@{
        Score     = $null
        Hosting   = $null
        ProxyFlag = $null
        Isp       = $null
    }
    if ($Scamalytics -and $Scamalytics -match 'Fraud Score:\s*(\d+)') {
        $result.Score = [int]$Matches[1]
    }
    if ($IpApiRaw) {
        try {
            $j = $IpApiRaw | ConvertFrom-Json
            if ($j.status -eq 'success') {
                $result.Hosting = [bool]$j.hosting
                $result.ProxyFlag = [bool]$j.proxy
                $result.Isp = $j.isp
            }
        } catch { }
    }
    return $result
}

function Get-FraudInfo {
    param([string]$Ip, [string]$Proxy)
    $batch = Invoke-CurlBatch -Requests @(
        [pscustomobject]@{ Id = 'scam'; Url = ("https://scamalytics.com/ip/{0}" -f $Ip); Proxy = $Proxy; TimeoutSec = 10 },
        [pscustomobject]@{ Id = 'ipapi'; Url = ("http://ip-api.com/json/{0}?fields=status,countryCode,proxy,hosting,isp,org" -f $Ip); Proxy = $Proxy; TimeoutSec = 8 }
    )
    return ConvertFrom-FraudResponses -Scamalytics $batch['scam'] -IpApiRaw $batch['ipapi']
}

function ConvertFrom-DnsResponse {
    param([string]$Raw)
    if (-not $Raw) { return $null }
    try {
        $j = $Raw | ConvertFrom-Json
        if ($j.dns) {
            return [pscustomobject]@{
                Ip  = $j.dns.ip
                Geo = $j.dns.geo
            }
        }
    } catch { }
    return $null
}

function Get-DnsInfo {
    param([string]$Proxy)
    $raw = Invoke-CurlText -Url 'https://edns.ip-api.com/json' -Proxy $Proxy -Follow -TimeoutSec 10
    return ConvertFrom-DnsResponse -Raw $raw
}

function ConvertFrom-DateHeader {
    param([string]$Headers)
    if (-not $Headers) { return $null }
    $line = ($Headers -split "`r?`n" | Where-Object { $_ -match '^Date:' } | Select-Object -First 1)
    if (-not $line) { return $null }
    $value = ($line -replace '^Date:\s*', '').Trim()
    try {
        $server = [DateTimeOffset]::Parse($value, [Globalization.CultureInfo]::InvariantCulture)
        return [int][math]::Round(($server - [DateTimeOffset]::UtcNow).TotalSeconds)
    } catch {
        return $null
    }
}

function Get-ClockSkew {
    param([string]$Proxy)
    $headers = Invoke-CurlText -Url 'http://www.baidu.com/' -Direct -HeadersOnly -TimeoutSec 4 -ConnectTimeoutSec 3
    $skew = ConvertFrom-DateHeader -Headers $headers
    if ($null -ne $skew) { return $skew }
    $headers = Invoke-CurlText -Url 'https://www.cloudflare.com/' -Direct -HeadersOnly -TimeoutSec 5 -ConnectTimeoutSec 4
    return ConvertFrom-DateHeader -Headers $headers
}

# ---------------------------------------------------------------------------
# 桌面应用
# ---------------------------------------------------------------------------

function Get-AppInfo {
    param([string]$AppKey)
    $cfg = $script:Config.apps.$AppKey
    if (-not $cfg) {
        throw "未知应用：$AppKey"
    }

    $packages = @(Get-AppxPackage -Name $cfg.packageName -ErrorAction SilentlyContinue | Sort-Object Version -Descending)
    $pkg = $packages | Select-Object -First 1
    if (-not $pkg) {
        throw "未找到已安装的 $($cfg.displayName)（包名 $($cfg.packageName)）"
    }

    $exe = Join-Path $pkg.InstallLocation $cfg.exeRelative
    if (-not (Test-Path $exe)) {
        throw "应用主程序不存在：$exe"
    }

    $appId = $cfg.appId
    if (-not $appId) {
        $startApp = Get-StartApps | Where-Object { $_.Name -eq $cfg.displayName } | Select-Object -First 1
        if ($startApp) { $appId = $startApp.AppID }
    }
    if (-not $appId) {
        throw "无法解析 $($cfg.displayName) 的 AppID，请检查 config.json"
    }

    return [pscustomobject]@{
        Key         = $AppKey
        DisplayName = $cfg.displayName
        PackageName = $cfg.packageName
        Package     = $pkg
        Version     = $pkg.Version.ToString()
        AppId       = $appId
        ProcessName = $cfg.processName
        ExePath     = $exe
    }
}

function Get-AppProcesses {
    param($AppInfo)
    $pkgToken = "\WindowsApps\$($AppInfo.PackageName)_"
    $exeName = "$($AppInfo.ProcessName).exe"
    $result = @()
    foreach ($p in @(Get-Process -Name $AppInfo.ProcessName -ErrorAction SilentlyContinue)) {
        try {
            $path = $p.Path
            if ($path -and $path -like "*$pkgToken*" -and $path -like "*\$exeName") {
                $result += $p
            }
        } catch { }
    }
    return $result
}

function Close-App {
    param($AppInfo)
    $procs = @(Get-AppProcesses $AppInfo)
    if ($procs.Count -eq 0) { return $true }

    $main = @($procs | Where-Object { $_.MainWindowHandle -ne 0 })
    foreach ($p in $main) {
        try { [void]$p.CloseMainWindow() } catch { }
    }

    Start-Sleep -Seconds 4
    foreach ($p in @(Get-AppProcesses $AppInfo)) {
        try { & taskkill.exe /PID $p.Id /T /F 2>$null | Out-Null } catch { }
    }

    if ($AppInfo.Key -eq 'codex') {
        $backend = @(Get-Process -Name 'codex' -ErrorAction SilentlyContinue | Where-Object {
            try {
                $path = $_.Path
                $path -like '*\AppData\Local\OpenAI\Codex\bin\*' -or $path -like '*\WindowsApps\OpenAI.Codex_*\app\resources\codex.exe'
            } catch { $false }
        })
        foreach ($p in $backend) {
            try { & taskkill.exe /PID $p.Id /T /F 2>$null | Out-Null } catch { }
        }
    }

    Start-Sleep -Seconds 2
    return (@(Get-AppProcesses $AppInfo).Count -eq 0)
}

function Initialize-Activator {
    if ('AIGuard.AppActivator' -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

namespace AIGuard {
    [ComImport, Guid("2e941141-7f97-4756-ba1d-9decde894a3d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IApplicationActivationManager {
        [PreserveSig] int ActivateApplication([In] string appUserModelId, [In] string arguments, [In] ActivateOptions options, [Out] out uint processId);
        [PreserveSig] int ActivateForFile([In] string appUserModelId, [In] object itemArray, [In] string verb, [Out] out uint processId);
        [PreserveSig] int ActivateForProtocol([In] string appUserModelId, [In] object itemArray, [Out] out uint processId);
    }

    public enum ActivateOptions { None = 0, DesignMode = 1, NoErrorUI = 2, NoSplashScreen = 4 }

    [ComImport, Guid("45BA127D-10A8-46EA-8AB7-56EA9078943C")]
    public class ApplicationActivationManager { }

    public static class AppActivator {
        public static uint Activate(string appId, string args) {
            var mgr = (IApplicationActivationManager)new ApplicationActivationManager();
            uint procId;
            int hr = mgr.ActivateApplication(appId, args, ActivateOptions.None, out procId);
            Marshal.ThrowExceptionForHR(hr);
            return procId;
        }
    }
}
"@
}

function Start-App {
    param($AppInfo, [string]$ArgString)
    Initialize-Activator
    try {
        $procId = [AIGuard.AppActivator]::Activate($AppInfo.AppId, $ArgString)
        Write-Log 'activate' @{ app = $AppInfo.Key; pid = $procId; appId = $AppInfo.AppId }
        return [uint32]$procId
    } catch {
        $message = $_.Exception.Message
        Write-Host ("应用身份激活失败：{0}" -f $message) -ForegroundColor Yellow
        Write-Host '尝试直接启动主程序（可能影响 MSIX 身份/登录状态）...' -ForegroundColor Yellow
        $p = Start-Process -FilePath $AppInfo.ExePath -ArgumentList $ArgString -PassThru
        Write-Log 'direct-launch' @{ app = $AppInfo.Key; pid = $p.Id; error = $message }
        return [uint32]$p.Id
    }
}

function Build-LaunchArguments {
    $proxyUrl = Resolve-ProxyUrl
    $bypass = @('localhost', '127.0.0.1', '::1')
    $routing = Get-RoutingBackup
    if ($routing -and $routing.active) { $bypass += @(Get-AppBypassRules) }
    $list = @(
        ("--proxy-server=" + $proxyUrl),
        ('--proxy-bypass-list="' + (@($bypass | Sort-Object -Unique) -join ';') + '"')
    )
    foreach ($s in @($script:Config.launch.extraSwitches)) {
        if ($s) { $list += [string]$s }
    }
    return ($list -join ' ')
}

# ---------------------------------------------------------------------------
# 启动前体检
# ---------------------------------------------------------------------------

function Get-TimestampAgeSeconds {
    param([string]$Value)
    if (-not $Value) { return $null }
    try {
        $age = ((Get-Date) - [datetime]::Parse($Value)).TotalSeconds
        if ($age -ge 0) { return $age }
    } catch { }
    return $null
}

function Get-EnvironmentProbe {
    param([int]$MaxAge = 0)

    $cachePath = Join-Path $StateDir 'probe-cache.json'
    $cached = $null
    if (Test-Path $cachePath) {
        try { $cached = [IO.File]::ReadAllText($cachePath, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $cached = $null }
    }
    $cacheAge = if ($cached) { Get-TimestampAgeSeconds ([string]$cached.At) } else { $null }
    if ($MaxAge -gt 0 -and $null -ne $cacheAge -and $cacheAge -lt $MaxAge) {
        return [pscustomobject]@{
            ProxyOk  = [bool]$cached.ProxyOk
            ProxyUrl = if ($cached.ProxyUrl) { $cached.ProxyUrl } else { [string]$script:Config.proxy.url }
            Ip       = $cached.Ip
            Fraud    = $cached.Fraud
            Dns      = $cached.Dns
            Skew     = $cached.Skew
            Direct   = $cached.Direct
            Cached   = $true
        }
    }

    $proxyUrl = Resolve-ProxyUrl
    $proxyUri = [Uri]$proxyUrl
    $preferredSource = if ($cached -and $cached.Ip -and $cached.Ip.Source) { [string]$cached.Ip.Source } else { 'ipwho' }
    $probe = [pscustomobject]@{
        ProxyOk = Test-TcpPort -HostName $proxyUri.Host -Port $proxyUri.Port -TimeoutMs 1800
        ProxyUrl = $proxyUrl
        Ip      = $null
        Fraud   = $null
        Dns     = $null
        Skew    = $null
        Direct  = $null
        Cached  = $false
    }

    $reuseDirect = $false
    if ($cached -and $cached.Direct) {
        $directStamp = if ($cached.DirectAt) { [string]$cached.DirectAt } else { [string]$cached.At }
        $directAge = Get-TimestampAgeSeconds $directStamp
        if ($null -ne $directAge -and $directAge -lt 300) {
            $probe.Direct = $cached.Direct
            $reuseDirect = $true
        }
    }
    $reuseDns = $false
    if ($cached -and $cached.Dns -and ((-not $cached.ProxyUrl) -or [string]$cached.ProxyUrl -eq $proxyUrl)) {
        $dnsStamp = if ($cached.DnsAt) { [string]$cached.DnsAt } else { [string]$cached.At }
        $dnsAge = Get-TimestampAgeSeconds $dnsStamp
        if ($null -ne $dnsAge -and $dnsAge -lt 1800) {
            $probe.Dns = $cached.Dns
            $reuseDns = $true
        }
    }

    $endpointList = @(Get-IpEndpoints | Sort-Object @{ Expression = { if ($_.Source -eq $preferredSource) { 0 } else { 1 } } })
    $ipHandles = New-Object System.Collections.ArrayList
    $directHandles = New-Object System.Collections.ArrayList
    $dnsHandle = $null
    $skewHandle = $null
    if ($probe.ProxyOk) {
        foreach ($ep in $endpointList) {
            [void]$ipHandles.Add((Start-CurlRequest -Url $ep.Url -Proxy $proxyUrl -Tag $ep.Source -TimeoutSec 9))
        }
        if (-not $reuseDns) { $dnsHandle = Start-CurlRequest -Url 'https://edns.ip-api.com/json' -Proxy $proxyUrl -Follow -TimeoutSec 8 }
        $skewHandle = Start-CurlRequest -Url 'http://www.baidu.com/' -Direct -HeadersOnly -TimeoutSec 5 -ConnectTimeoutSec 3
    }
    if (-not $reuseDirect) {
        foreach ($ep in $endpointList) {
            [void]$directHandles.Add((Start-CurlRequest -Url $ep.Url -Direct -Tag $ep.Source -TimeoutSec 8))
        }
    }

    $dnsText = $null
    $skewText = $null
    $scamText = $null
    $ipApiText = $null
    $fraudHandles = New-Object System.Collections.ArrayList
    $fraudStarted = $false
    $reuseFraud = $false
    $deadline = (Get-Date).AddSeconds(11)
    while ((Get-Date) -lt $deadline) {
        if ($ipHandles.Count -gt 0) {
            $next = New-Object System.Collections.ArrayList
            foreach ($handle in $ipHandles) {
                if ($handle.Process.HasExited) {
                    if (-not $probe.Ip) {
                        $candidate = ConvertFrom-IpResponse -Source $handle.Tag -Raw (Read-CurlRequest $handle)
                        if ($candidate) { $probe.Ip = $candidate }
                    }
                    Stop-CurlRequest $handle
                } elseif ($probe.Ip) {
                    Stop-CurlRequest $handle
                } else {
                    [void]$next.Add($handle)
                }
            }
            $ipHandles = $next
        }
        if ($directHandles.Count -gt 0) {
            $next = New-Object System.Collections.ArrayList
            foreach ($handle in $directHandles) {
                if ($handle.Process.HasExited) {
                    if (-not $probe.Direct) {
                        $candidate = ConvertFrom-IpResponse -Source $handle.Tag -Raw (Read-CurlRequest $handle)
                        if ($candidate) { $probe.Direct = $candidate }
                    }
                    Stop-CurlRequest $handle
                } elseif ($probe.Direct) {
                    Stop-CurlRequest $handle
                } else {
                    [void]$next.Add($handle)
                }
            }
            $directHandles = $next
        }
        if ($probe.ProxyOk -and $probe.Ip -and -not $fraudStarted) {
            $fraudStarted = $true
            if ($cached -and $cached.Fraud -and $cached.Ip -and $cached.Ip.Ip -eq $probe.Ip.Ip) {
                $fraudStamp = if ($cached.FraudAt) { [string]$cached.FraudAt } else { [string]$cached.At }
                $fraudAge = Get-TimestampAgeSeconds $fraudStamp
                if ($null -ne $fraudAge -and $fraudAge -lt 900) {
                    $probe.Fraud = $cached.Fraud
                    $reuseFraud = $true
                }
            }
            if (-not $reuseFraud) {
                [void]$fraudHandles.Add((Start-CurlRequest -Url ("https://scamalytics.com/ip/{0}" -f $probe.Ip.Ip) -Proxy $proxyUrl -Tag 'scam' -TimeoutSec 8))
                [void]$fraudHandles.Add((Start-CurlRequest -Url ("http://ip-api.com/json/{0}?fields=status,countryCode,proxy,hosting,isp,org" -f $probe.Ip.Ip) -Proxy $proxyUrl -Tag 'ipapi' -TimeoutSec 7))
            }
        }
        if ($fraudHandles.Count -gt 0) {
            $nextFraud = New-Object System.Collections.ArrayList
            foreach ($handle in $fraudHandles) {
                if ($handle.Process.HasExited) {
                    if ($handle.Tag -eq 'scam') { $scamText = Read-CurlRequest $handle } else { $ipApiText = Read-CurlRequest $handle }
                    Stop-CurlRequest $handle
                } else {
                    [void]$nextFraud.Add($handle)
                }
            }
            $fraudHandles = $nextFraud
            if ($fraudHandles.Count -eq 0 -and -not $reuseFraud) {
                $probe.Fraud = ConvertFrom-FraudResponses -Scamalytics $scamText -IpApiRaw $ipApiText
            }
        }
        if ($dnsHandle -and $dnsHandle.Process.HasExited) {
            $dnsText = Read-CurlRequest $dnsHandle
            Stop-CurlRequest $dnsHandle
            $dnsHandle = $null
        }
        if ($skewHandle -and $skewHandle.Process.HasExited) {
            $skewText = Read-CurlRequest $skewHandle
            Stop-CurlRequest $skewHandle
            $skewHandle = $null
        }
        if ($ipHandles.Count -eq 0 -and $directHandles.Count -eq 0 -and $fraudHandles.Count -eq 0 -and $null -eq $dnsHandle -and $null -eq $skewHandle) { break }
        Start-Sleep -Milliseconds 50
    }
    foreach ($handle in $ipHandles) { Stop-CurlRequest $handle }
    foreach ($handle in $directHandles) { Stop-CurlRequest $handle }
    foreach ($handle in $fraudHandles) { Stop-CurlRequest $handle }
    if ($dnsHandle) { Stop-CurlRequest $dnsHandle }
    if ($skewHandle) { Stop-CurlRequest $skewHandle }
    if ($fraudStarted -and -not $reuseFraud -and -not $probe.Fraud) {
        $probe.Fraud = ConvertFrom-FraudResponses -Scamalytics $scamText -IpApiRaw $ipApiText
    }

    $dnsFetched = $false
    if ($probe.ProxyOk) {
        if (-not $reuseDns) {
            $freshDns = ConvertFrom-DnsResponse -Raw $dnsText
            if ($freshDns) { $probe.Dns = $freshDns; $dnsFetched = $true }
            elseif ($cached -and $cached.Dns) {
                $dnsStamp = if ($cached.DnsAt) { [string]$cached.DnsAt } else { [string]$cached.At }
                $dnsAge = Get-TimestampAgeSeconds $dnsStamp
                if ($null -ne $dnsAge -and $dnsAge -lt 7200) { $probe.Dns = $cached.Dns; $reuseDns = $true }
            }
        }
        $probe.Skew = ConvertFrom-DateHeader -Headers $skewText
        if ($null -eq $probe.Skew) {
            $fallbackHeaders = Invoke-CurlText -Url 'https://www.cloudflare.com/' -Direct -HeadersOnly -TimeoutSec 5 -ConnectTimeoutSec 4
            $probe.Skew = ConvertFrom-DateHeader -Headers $fallbackHeaders
        }
    }

    try {
        $now = (Get-Date).ToString('o')
        $payload = [ordered]@{
            At       = $now
            ProxyOk  = $probe.ProxyOk
            ProxyUrl = $probe.ProxyUrl
            Ip       = $probe.Ip
            Fraud    = $probe.Fraud
            FraudAt  = if ($reuseFraud -and $cached -and $cached.FraudAt) { [string]$cached.FraudAt } elseif ($probe.Fraud) { $now } else { $null }
            Dns      = $probe.Dns
            DnsAt    = if ($dnsFetched) { $now } elseif ($reuseDns -and $cached -and $cached.DnsAt) { [string]$cached.DnsAt } elseif ($probe.Dns) { $now } else { $null }
            Skew     = $probe.Skew
            Direct   = $probe.Direct
            DirectAt = if ($reuseDirect -and $cached -and $cached.DirectAt) { [string]$cached.DirectAt } elseif ($probe.Direct) { $now } else { $null }
        }
        [IO.File]::WriteAllText($cachePath, ($payload | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding $false))
    } catch { }

    return $probe
}

function Invoke-Preflight {
    param($AppInfo, [switch]$Doctor, $Probe, $FirewallRuleCount = $null)

    $checks = New-Object System.Collections.ArrayList
    if ($null -eq $Probe) { $Probe = Get-EnvironmentProbe -MaxAge 0 }
    $proxyUrl = if ($Probe.ProxyUrl) { [string]$Probe.ProxyUrl } else { Resolve-ProxyUrl }
    $proxyUri = [Uri]$proxyUrl
    $proxyOk = [bool]$Probe.ProxyOk

    if ($proxyOk) {
        [void]$checks.Add([pscustomobject]@{ Name = '代理端口'; Status = 'PASS'; Detail = ("{0}:{1} 可连接" -f $proxyUri.Host, $proxyUri.Port) })
    } else {
        [void]$checks.Add([pscustomobject]@{ Name = '代理端口'; Status = 'FAIL'; Detail = ("{0}:{1} 不可连接，请先启动代理客户端" -f $proxyUri.Host, $proxyUri.Port) })
    }

    $ip = $null
    $fraud = $null
    $dns = $null
    $skew = $null

    if ($proxyOk) {
        if ($null -ne $Probe) {
            $ip = $Probe.Ip
            $fraud = $Probe.Fraud
            $dns = $Probe.Dns
            $skew = $Probe.Skew
        } else {
            $ip = Get-IpInfo -Proxy $proxyUrl
        }
        if ($ip) {
            $countryOk = ($ip.Country -eq $script:Config.expected.country)
            $tzOk = ($ip.Timezone -eq $script:Config.expected.timezone)
            $detail = "{0} · {1}, {2} · {3} · {4}" -f $ip.Ip, $ip.City, $ip.Country, $ip.Timezone, $ip.Org
            if ($countryOk -and $tzOk) {
                [void]$checks.Add([pscustomobject]@{ Name = '出口 IP'; Status = 'PASS'; Detail = $detail })
            } else {
                [void]$checks.Add([pscustomobject]@{ Name = '出口 IP'; Status = 'FAIL'; Detail = ($detail + ("；要求 {0} / {1}" -f $script:Config.expected.country, $script:Config.expected.timezone)) })
            }

            if ($null -eq $Probe) { $fraud = Get-FraudInfo -Ip $ip.Ip -Proxy $proxyUrl }
            if ($null -ne $fraud.Score) {
                if ($fraud.Score -gt [int]$script:Config.ipPolicy.maxFraudScore) {
                    [void]$checks.Add([pscustomobject]@{ Name = 'IP 信誉'; Status = 'FAIL'; Detail = ("Fraud Score {0}，超过阈值 {1}" -f $fraud.Score, $script:Config.ipPolicy.maxFraudScore) })
                } else {
                    [void]$checks.Add([pscustomobject]@{ Name = 'IP 信誉'; Status = 'PASS'; Detail = ("Fraud Score {0}/{1}" -f $fraud.Score, $script:Config.ipPolicy.maxFraudScore) })
                }
            } else {
                [void]$checks.Add([pscustomobject]@{ Name = 'IP 信誉'; Status = 'WARN'; Detail = 'Scamalytics 未返回评分，已跳过' })
            }

            if ($fraud.Hosting -eq $true -and $script:Config.ipPolicy.warnOnHosting) {
                [void]$checks.Add([pscustomobject]@{ Name = 'IP 类型'; Status = 'WARN'; Detail = ("ip-api 标记为 hosting/datacenter（{0}）" -f $fraud.Isp) })
            } elseif ($fraud.ProxyFlag -eq $true -and $script:Config.ipPolicy.warnOnProxyFlag) {
                [void]$checks.Add([pscustomobject]@{ Name = 'IP 类型'; Status = 'WARN'; Detail = ("ip-api 标记为 proxy/VPN（{0}）" -f $fraud.Isp) })
            } else {
                [void]$checks.Add([pscustomobject]@{ Name = 'IP 类型'; Status = 'PASS'; Detail = ("hosting={0} proxy={1}" -f $fraud.Hosting, $fraud.ProxyFlag) })
            }
        } else {
            [void]$checks.Add([pscustomobject]@{ Name = '出口 IP'; Status = 'FAIL'; Detail = '无法通过代理读取出口 IP' })
        }

        if ($null -eq $Probe) { $dns = Get-DnsInfo -Proxy $proxyUrl }
        if ($dns) {
            $dnsOk = $dns.Geo -like ("*" + $script:Config.expected.countryName + "*")
            if ($dnsOk) {
                [void]$checks.Add([pscustomobject]@{ Name = 'DNS 出口'; Status = 'PASS'; Detail = ("{0} · {1}" -f $dns.Ip, $dns.Geo) })
            } elseif ($script:Config.dns.requireCountryMatch) {
                [void]$checks.Add([pscustomobject]@{ Name = 'DNS 出口'; Status = 'FAIL'; Detail = ("{0} · {1}；与出口国家不一致" -f $dns.Ip, $dns.Geo) })
            } else {
                [void]$checks.Add([pscustomobject]@{ Name = 'DNS 出口'; Status = 'WARN'; Detail = ("{0} · {1}" -f $dns.Ip, $dns.Geo) })
            }
        } else {
            [void]$checks.Add([pscustomobject]@{ Name = 'DNS 出口'; Status = 'WARN'; Detail = 'DNS 泄露检测未返回结果' })
        }

        if ($null -eq $Probe) { $skew = Get-ClockSkew -Proxy $proxyUrl }
        if ($null -ne $skew) {
            if ([math]::Abs($skew) -gt [int]$script:Config.clock.maxSkewSeconds) {
                [void]$checks.Add([pscustomobject]@{ Name = '时钟偏差'; Status = 'FAIL'; Detail = ("{0} 秒，超过 {1} 秒" -f $skew, $script:Config.clock.maxSkewSeconds) })
            } else {
                [void]$checks.Add([pscustomobject]@{ Name = '时钟偏差'; Status = 'PASS'; Detail = ("{0} 秒" -f $skew) })
            }
        } else {
            [void]$checks.Add([pscustomobject]@{ Name = '时钟偏差'; Status = 'WARN'; Detail = '无法读取网络时间' })
        }
    } else {
        [void]$checks.Add([pscustomobject]@{ Name = '出口 IP'; Status = 'FAIL'; Detail = '代理不可用，跳过网络检测' })
        [void]$checks.Add([pscustomobject]@{ Name = 'DNS 出口'; Status = 'FAIL'; Detail = '代理不可用，跳过 DNS 检测' })
        [void]$checks.Add([pscustomobject]@{ Name = '时钟偏差'; Status = 'FAIL'; Detail = '代理不可用，跳过时钟检测' })
    }

    $state = Get-State
    $trusted = $state.trustedIps[$AppInfo.Key]
    $ipChanged = $false
    $regionChanged = $false
    if ($ip) {
        $regionKey = Get-RegionKey $ip
        $regionName = Get-RegionName $ip
        $trustedRegion = ''
        if ($trusted) {
            if ($trusted.regionKey) { $trustedRegion = [string]$trusted.regionKey }
            elseif ($trusted.region -and $trusted.country) { $trustedRegion = ('{0}|{1}' -f $trusted.country, $trusted.region) }
            elseif ($trusted.country) { $trustedRegion = [string]$trusted.country }
        }
        $sameRegion = if ($trusted -and ($trusted.regionKey -or $trusted.region)) { $trustedRegion -eq $regionKey } elseif ($trusted) { $trusted.country -eq $ip.Country } else { $true }
        if ($trustedRegion -and -not $sameRegion) {
            $regionChanged = $true
            $detail = "上次地区 {0}，本次 {1}；当前 IP {2}" -f $(if ($trusted.region) { "$($trusted.region), $($trusted.country)" } else { $trusted.country }), $regionName, $ip.Ip
            if ($AcceptNewRegion -or $AcceptNewIp) {
                [void]$checks.Add([pscustomobject]@{ Name = '地区一致'; Status = 'WARN'; Detail = ($detail + '；已确认接受新地区') })
            } elseif ($NonInteractive) {
                [void]$checks.Add([pscustomobject]@{ Name = '地区一致'; Status = 'FAIL'; Detail = ($detail + '；跨地区启动需要确认') })
            } else {
                [void]$checks.Add([pscustomobject]@{ Name = '地区一致'; Status = 'WARN'; Detail = ($detail + '；启动前需确认') })
            }
        } elseif ($trusted) {
            $ipNote = if ($trusted.ip -ne $ip.Ip) { '；IP 已变化，按地区策略自动允许' } else { '' }
            [void]$checks.Add([pscustomobject]@{ Name = '地区一致'; Status = 'PASS'; Detail = ("{0}{1}" -f $regionName, $ipNote) })
        } else {
            [void]$checks.Add([pscustomobject]@{ Name = '地区一致'; Status = 'INFO'; Detail = ("首次运行，启动成功后记录 {0}；同地区 IP 可自由变化" -f $regionName) })
        }
    }

    $sysTz = (Get-TimeZone).Id
    if ($sysTz -eq $script:Config.expected.windowsTimezone) {
        [void]$checks.Add([pscustomobject]@{ Name = '系统时区'; Status = 'PASS'; Detail = $sysTz })
    } else {
        $detail = "当前 {0}，应为 {1}（桌面端读取系统时区）" -f $sysTz, $script:Config.expected.windowsTimezone
        if ($script:Config.system.requireTimezoneMatch -and -not $AllowSystemMismatch) {
            [void]$checks.Add([pscustomobject]@{ Name = '系统时区'; Status = 'FAIL'; Detail = ($detail + '；请先运行「系统对齐」') })
        } else {
            [void]$checks.Add([pscustomobject]@{ Name = '系统时区'; Status = 'WARN'; Detail = ($detail + '；已按兼容模式继续') })
        }
    }

    $culture = (Get-Culture).Name
    if ($culture -eq $script:Config.expected.locale) {
        [void]$checks.Add([pscustomobject]@{ Name = '系统区域'; Status = 'PASS'; Detail = $culture })
    } elseif ($script:Config.system.warnOnCultureMismatch) {
        [void]$checks.Add([pscustomobject]@{ Name = '系统区域'; Status = 'WARN'; Detail = ("当前 {0}，建议 {1}；HTTP 语言已由启动参数对齐" -f $culture, $script:Config.expected.locale) })
    }

    $geoId = $null
    try { $geoId = (Get-WinHomeLocation).GeoId } catch { }
    if ($null -ne $geoId) {
        if ($geoId -eq [int]$script:Config.expected.geoId) {
            [void]$checks.Add([pscustomobject]@{ Name = '系统国家'; Status = 'PASS'; Detail = ("GeoId {0}" -f $geoId) })
        } else {
            [void]$checks.Add([pscustomobject]@{ Name = '系统国家'; Status = 'WARN'; Detail = ("当前 GeoId {0}，建议 {1}" -f $geoId, $script:Config.expected.geoId) })
        }
    }

    $running = @(Get-AppProcesses $AppInfo)
    if ($running.Count -gt 0) {
        [void]$checks.Add([pscustomobject]@{ Name = '单实例'; Status = 'WARN'; Detail = ("检测到 {0} 个进程正在运行，启动前需关闭" -f $running.Count) })
    } else {
        [void]$checks.Add([pscustomobject]@{ Name = '单实例'; Status = 'PASS'; Detail = '未运行' })
    }

    $lastVersion = $state.lastVersions[$AppInfo.Key]
    if ($lastVersion -and $lastVersion -ne $AppInfo.Version) {
        [void]$checks.Add([pscustomobject]@{ Name = '应用版本'; Status = 'INFO'; Detail = ("{0} -> {1}" -f $lastVersion, $AppInfo.Version) })
    } else {
        [void]$checks.Add([pscustomobject]@{ Name = '应用版本'; Status = 'PASS'; Detail = $AppInfo.Version })
    }

    if ($null -eq $FirewallRuleCount) {
        try { $FirewallRuleCount = @(Get-NetFirewallRule -DisplayName 'AI Guard - *' -ErrorAction SilentlyContinue).Count } catch { $FirewallRuleCount = 0 }
    }
    if ([int]$FirewallRuleCount -gt 0) {
        [void]$checks.Add([pscustomobject]@{ Name = '网络锁'; Status = 'INFO'; Detail = ("已安装 {0} 条规则（可选）" -f [int]$FirewallRuleCount) })
    } else {
        [void]$checks.Add([pscustomobject]@{ Name = '网络锁'; Status = 'INFO'; Detail = '未安装（可选，默认无需开启）' })
    }

    if ($Doctor) {
        if ($null -ne $Probe) { $direct = $Probe.Direct } else { $direct = Get-IpInfo -Direct }
        if ($direct) {
            [void]$checks.Add([pscustomobject]@{ Name = '直连出口'; Status = 'INFO'; Detail = ("{0} · {1} · {2}" -f $direct.Ip, $direct.Country, $direct.Org) })
        }
    }

    return [pscustomobject]@{
        Checks    = @($checks)
        Ip        = $ip
        Fraud     = $fraud
        Dns       = $dns
        Skew      = $skew
        IpChanged = $ipChanged
        RegionChanged = $regionChanged
        Trusted   = $trusted
        Running   = $running
        Failures  = @($checks | Where-Object { $_.Status -eq 'FAIL' })
        Warnings  = @($checks | Where-Object { $_.Status -eq 'WARN' })
        AppVersion = $AppInfo.Version
    }
}

# ---------------------------------------------------------------------------
# 启动
# ---------------------------------------------------------------------------

function Invoke-Launch {
    param([string]$AppKey)
    if (-not $AppKey) {
        Write-Host '缺少 -App 参数（claude 或 codex）。' -ForegroundColor Red
        return 2
    }
    try { [void](Invoke-ProxyFailover -Quiet -Reason 'launch') } catch { Write-Log 'proxy-failover-error' @{ error = $_.Exception.Message } }

    $appInfo = $null
    try {
        $appInfo = Get-AppInfo -AppKey $AppKey
    } catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        return 2
    }

    Show-Banner
    Write-Host ("应用：{0}    版本：{1}" -f $appInfo.DisplayName, $appInfo.Version) -ForegroundColor White
    Write-Host ("包：{0}" -f $appInfo.PackageName) -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '正在执行启动前体检...' -ForegroundColor Cyan

    $pre = Invoke-Preflight -AppInfo $appInfo
    Write-Preflight -Result $pre
    Write-Host ''

    if ($pre.Failures.Count -gt 0) {
        Write-Host ("体检未通过：{0} 项失败。已阻止启动。" -f $pre.Failures.Count) -ForegroundColor Red
        $ipText = if ($pre.Ip) { $pre.Ip.Ip } else { '' }
        Write-Log 'launch-blocked' @{ app = $AppKey; ip = $ipText; failures = @($pre.Failures | ForEach-Object { $_.Name }) }
        return 2
    }

    if ($pre.Warnings.Count -gt 0) {
        Write-Host ("有 {0} 项警告，请留意。" -f $pre.Warnings.Count) -ForegroundColor Yellow
    }

    if ($pre.RegionChanged -and -not $AcceptNewRegion -and -not $AcceptNewIp) {
        if ($NonInteractive) {
            Write-Host '出口地区已变化，非交互模式拒绝启动。' -ForegroundColor Red
            return 3
        }
        Write-Host ''
        Write-Host '出口地区已变化。同地区换 IP 会自动允许，跨国家或州/省才需要确认。' -ForegroundColor Yellow
        Write-Host ("上次：{0}    本次：{1}（{2}）" -f $pre.Trusted.country, $pre.Ip.Region, $pre.Ip.Country) -ForegroundColor Yellow
        $answer = Read-Host '确认切换到新地区，输入 TRUST 继续；直接回车中止'
        if ($answer -ne 'TRUST') {
            Write-Host '已中止。' -ForegroundColor Red
            Write-Log 'launch-abort-region' @{ app = $AppKey; old = $pre.Trusted.country; new = $pre.Ip.Country; region = $pre.Ip.Region }
            return 3
        }
    }

    if ($pre.Running.Count -gt 0) {
        $doClose = $false
        if ($CloseRunning) {
            Write-Host ("检测到 {0} 个 {1} 进程正在运行，按 -CloseRunning 关闭后重启。" -f $pre.Running.Count, $appInfo.DisplayName) -ForegroundColor Yellow
            $doClose = $true
        } elseif ($NonInteractive) {
            Write-Host '应用正在运行，非交互模式拒绝启动。' -ForegroundColor Red
            return 3
        } else {
            Write-Host ''
            Write-Host ("检测到 {0} 个 {1} 进程正在运行。" -f $pre.Running.Count, $appInfo.DisplayName) -ForegroundColor Yellow
            Write-Host '新启动不会把代理参数注入已运行的实例，必须关闭后重启。' -ForegroundColor Yellow
            $answer = Read-Host '输入 1 关闭并重启；直接回车取消'
            if ($answer -eq '1') {
                $doClose = $true
            } else {
                Write-Host '已取消。' -ForegroundColor Yellow
                return 3
            }
        }
        Write-Host '正在关闭...' -ForegroundColor Cyan
        $closed = Close-App -AppInfo $appInfo
        if (-not $closed) {
            Write-Host '无法完全关闭应用，请手动退出后重试。' -ForegroundColor Red
            return 3
        }
        Start-Sleep -Seconds 1
    }

    $argString = Build-LaunchArguments
    Write-Host ''
    Write-Host '正在注入代理与隐私参数...' -ForegroundColor Cyan
    Write-Host ("  --proxy-server={0}" -f $script:Config.proxy.url) -ForegroundColor DarkGray
    Write-Host '  WebRTC=disable_non_proxied_udp / QUIC=off / 后台联网=off' -ForegroundColor DarkGray
    Write-Host ''

    try {
        $procId = Start-App -AppInfo $appInfo -ArgString $argString
    } catch {
        Write-Host ("启动失败：{0}" -f $_.Exception.Message) -ForegroundColor Red
        Write-Log 'launch-failed' @{ app = $AppKey; error = $_.Exception.Message }
        return 4
    }

    $started = $false
    for ($i = 0; $i -lt 12; $i++) {
        Start-Sleep -Seconds 1
        if (@(Get-AppProcesses -AppInfo $appInfo).Count -gt 0) {
            $started = $true
            break
        }
    }
    if (-not $started) {
        Write-Host '应用未在 12 秒内启动，请查看系统事件或手动启动确认。' -ForegroundColor Red
        Write-Log 'launch-not-detected' @{ app = $AppKey; pid = $procId }
        return 4
    }

    $state = Get-State
    if ($pre.Ip) {
        $state.trustedIps[$AppKey] = [pscustomobject]@{
            ip        = $pre.Ip.Ip
            country   = $pre.Ip.Country
            region    = $pre.Ip.Region
            regionKey = Get-RegionKey $pre.Ip
            city      = $pre.Ip.City
            timezone  = $pre.Ip.Timezone
            trustedAt = (Get-Date).ToString('o')
        }
    }
    $state.lastVersions[$AppKey] = $appInfo.Version
    Save-State -State $state

    $ipValue = if ($pre.Ip) { $pre.Ip.Ip } else { '' }
    Write-Log 'launch-ok' @{
        app      = $AppKey
        pid      = $procId
        ip       = $ipValue
        country  = if ($pre.Ip) { $pre.Ip.Country } else { '' }
        region   = if ($pre.Ip) { $pre.Ip.Region } else { '' }
        timezone = if ($pre.Ip) { $pre.Ip.Timezone } else { '' }
        version  = $appInfo.Version
        systemTz = (Get-TimeZone).Id
    }

    Write-Host ('已启动 {0}。代理与隐私参数已生效。' -f $appInfo.DisplayName) -ForegroundColor Green
    Write-Host '请保持代理客户端运行；节点断开时应用不会回落直连。' -ForegroundColor DarkGray
    return 0
}

# ---------------------------------------------------------------------------
# 体检
# ---------------------------------------------------------------------------

function Invoke-Doctor {
    Show-Banner
    try { [void](Invoke-ProxyFailover -Quiet -Reason 'doctor') } catch { Write-Log 'proxy-failover-error' @{ error = $_.Exception.Message } }
    Write-Host '环境体检（不启动应用）' -ForegroundColor Cyan
    $overall = 0
    $probe = Get-EnvironmentProbe -MaxAge 0
    $firewallCount = 0
    try { $firewallCount = @(Get-NetFirewallRule -DisplayName 'AI Guard - *' -ErrorAction SilentlyContinue).Count } catch { }

    foreach ($appKey in @('claude', 'codex')) {
        $display = $script:Config.apps.$appKey.displayName
        Write-Section $display
        try {
            $appInfo = Get-AppInfo -AppKey $appKey
            Write-Host ("安装路径：{0}" -f $appInfo.ExePath) -ForegroundColor DarkGray
            Write-Host ("应用版本：{0}" -f $appInfo.Version) -ForegroundColor DarkGray
            $pre = Invoke-Preflight -AppInfo $appInfo -Doctor -Probe $probe -FirewallRuleCount $firewallCount
            Write-Preflight -Result $pre
            if ($pre.Failures.Count -gt 0) { $overall++ }
        } catch {
            Write-Host ("  [FAIL] {0}" -f $_.Exception.Message) -ForegroundColor Red
            $overall++
        }
    }

    Write-Section '系统信息'
    Write-Host ("  时区：{0}" -f (Get-TimeZone).Id)
    Write-Host ("  区域：{0}" -f (Get-Culture).Name)
    try { Write-Host ("  GeoId：{0}" -f (Get-WinHomeLocation).GeoId) } catch { }
    Write-Host ("  代理：{0}" -f $script:Config.proxy.url)
    Write-Host ("  用户级 HTTPS_PROXY：{0}" -f [Environment]::GetEnvironmentVariable('HTTPS_PROXY', 'User'))
    Write-Host ''

    if ($overall -eq 0) {
        Write-Host '体检完成：没有阻断项。' -ForegroundColor Green
    } else {
        Write-Host ("体检完成：{0} 个应用存在阻断项。" -f $overall) -ForegroundColor Yellow
    }
    Write-Log 'doctor' @{ failures = $overall; timezone = (Get-TimeZone).Id; culture = (Get-Culture).Name }
    return 0
}

function Invoke-Status {
    if ($EnsureProxy) {
        try { [void](Invoke-ProxyFailover -Quiet -Reason 'status') } catch { Write-Log 'proxy-failover-error' @{ error = $_.Exception.Message } }
    }
    $probe = Get-EnvironmentProbe -MaxAge $MaxAge
    $state = Get-State
    $apps = [ordered]@{}
    $totalFail = 0
    $totalWarn = 0
    $rules = 0
    try { $rules = @(Get-NetFirewallRule -DisplayName 'AI Guard - *' -ErrorAction SilentlyContinue).Count } catch { }

    foreach ($key in @('claude', 'codex')) {
        $cfgApp = $script:Config.apps.$key
        $entry = [ordered]@{
            key         = $key
            name        = $cfgApp.displayName
            installed   = $false
            version     = ''
            running     = 0
            lastVersion = $state.lastVersions[$key]
            trustedIp   = $null
            trustedRegion = ''
            ipChanged   = $false
            regionChanged = $false
            failures    = 0
            warnings    = 0
            checks      = @()
            error       = $null
        }
        if ($state.trustedIps[$key]) {
            $entry.trustedIp = $state.trustedIps[$key].ip
            $trustedEntry = $state.trustedIps[$key]
            $entry.trustedRegion = if ($trustedEntry.region) { "$($trustedEntry.region), $($trustedEntry.country)" } else { [string]$trustedEntry.country }
        }
        try {
            $appInfo = Get-AppInfo -AppKey $key
            $entry.installed = $true
            $entry.version = $appInfo.Version
            $pre = Invoke-Preflight -AppInfo $appInfo -Probe $probe -FirewallRuleCount $rules
            $entry.checks = @($pre.Checks | ForEach-Object {
                [ordered]@{ name = $_.Name; status = $_.Status; detail = $_.Detail }
            })
            $entry.running = @($pre.Running).Count
            $entry.failures = @($pre.Failures).Count
            $entry.warnings = @($pre.Warnings).Count
            $entry.ipChanged = [bool]$pre.IpChanged
            $entry.regionChanged = [bool]$pre.RegionChanged
        } catch {
            $entry.error = $_.Exception.Message
            $entry.failures = 1
        }
        $totalFail += [int]$entry.failures
        $totalWarn += [int]$entry.warnings
        $apps[$key] = $entry
    }

    $geoId = $null
    try { $geoId = (Get-WinHomeLocation).GeoId } catch { }
    $routingStatus = Get-RoutingStatus
    if ($routingStatus.Enabled -and -not $routingStatus.Effective) { $totalWarn++ }
    if ($routingStatus.Enabled -and $routingStatus.AutoConfigUrl -and $routingStatus.AutoConfigUrl -ne $routingStatus.PacUrl) { $totalWarn++ }

    $payload = [ordered]@{
        generatedAt = (Get-Date).ToString('o')
        proxy       = [ordered]@{
            url = if ($probe.ProxyUrl) { $probe.ProxyUrl } else { $script:Config.proxy.url }
            configuredUrl = $script:Config.proxy.url
            ok  = [bool]$probe.ProxyOk
        }
        routing     = $routingStatus
        failover    = Get-ProxyFailoverStatus
        connectionGuard = Get-ConnectionGuardStatus
        github      = Get-GithubStatus
        ip          = $probe.Ip
        fraud       = $probe.Fraud
        dns         = $probe.Dns
        skew        = $probe.Skew
        direct      = $probe.Direct
        system      = [ordered]@{
            timezone         = (Get-TimeZone).Id
            culture          = (Get-Culture).Name
            geoId            = $geoId
            expectedTimezone = $script:Config.expected.windowsTimezone
            expectedCulture  = $script:Config.expected.locale
            expectedGeoId    = [int]$script:Config.expected.geoId
        }
        firewall    = [ordered]@{ rules = $rules }
        apps        = $apps
        health      = [ordered]@{ fail = $totalFail; warn = $totalWarn }
        cached      = [bool]$probe.Cached
    }

    $json = $payload | ConvertTo-Json -Depth 8
    try {
        $snapshotPath = Join-Path $StateDir 'last-status.json'
        [IO.File]::WriteAllText($snapshotPath, $json, (New-Object Text.UTF8Encoding $false))
    } catch { }

    if ($StatusFile) {
        $dir = Split-Path -Parent $StatusFile
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [IO.File]::WriteAllText($StatusFile, $json, (New-Object Text.UTF8Encoding $false))
    } else {
        Write-Output $json
    }
    return 0
}

# ---------------------------------------------------------------------------
# 系统对齐 / 恢复
# ---------------------------------------------------------------------------

function Invoke-Align {
    if (-not (Test-Admin)) {
        Write-Host '需要管理员权限来修改系统时区，正在请求提权...' -ForegroundColor Yellow
        $code = Invoke-Elevated -ActionName 'align'
        if ($code -eq 0) {
            Write-Host '系统对齐完成。' -ForegroundColor Green
        } else {
            Write-Host ("系统对齐未完成（退出码 {0}）。" -f $code) -ForegroundColor Red
        }
        return $code
    }

    Show-Banner
    Write-Host '系统对齐（时区 / 区域 / 国家）' -ForegroundColor Cyan

    if (-not (Test-Path $BackupPath)) {
        $backup = [ordered]@{
            timezone   = (Get-TimeZone).Id
            culture    = (Get-Culture).Name
            geoId      = $null
            capturedAt = (Get-Date).ToString('o')
        }
        try { $backup.geoId = (Get-WinHomeLocation).GeoId } catch { }
        [IO.File]::WriteAllText($BackupPath, ($backup | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false))
        Write-Host ("已备份当前设置：{0}" -f $BackupPath) -ForegroundColor DarkGray
    }

    $ok = $true

    try {
        Set-TimeZone -Id $script:Config.expected.windowsTimezone -ErrorAction Stop
        Write-Host ("[PASS] 时区 -> {0}" -f $script:Config.expected.windowsTimezone) -ForegroundColor Green
    } catch {
        Write-Host ("[FAIL] 时区：{0}" -f $_.Exception.Message) -ForegroundColor Red
        $ok = $false
    }

    try {
        Set-Culture $script:Config.expected.locale -ErrorAction Stop
        Write-Host ("[PASS] 区域 -> {0}" -f $script:Config.expected.locale) -ForegroundColor Green
    } catch {
        Write-Host ("[FAIL] 区域：{0}" -f $_.Exception.Message) -ForegroundColor Red
        $ok = $false
    }

    try {
        Set-WinHomeLocation -GeoId ([int]$script:Config.expected.geoId) -ErrorAction Stop
        Write-Host ("[PASS] 国家 -> GeoId {0}" -f $script:Config.expected.geoId) -ForegroundColor Green
    } catch {
        Write-Host ("[WARN] 国家：{0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }

    Write-Host ''
    Write-Host '说明：时区立即生效；区域/国家设置对新启动的应用生效，部分应用可能需要重新登录或重启。' -ForegroundColor Yellow
    Write-Log 'align' @{ timezone = (Get-TimeZone).Id; culture = (Get-Culture).Name; ok = $ok }
    if ($ok) { return 0 } else { return 4 }
}

function Invoke-Restore {
    if (-not (Test-Admin)) {
        Write-Host '需要管理员权限来恢复系统时区，正在请求提权...' -ForegroundColor Yellow
        $code = Invoke-Elevated -ActionName 'restore'
        if ($code -eq 0) {
            Write-Host '系统设置已恢复。' -ForegroundColor Green
        } else {
            Write-Host ("恢复未完成（退出码 {0}）。" -f $code) -ForegroundColor Red
        }
        return $code
    }

    Show-Banner
    Write-Host '恢复系统时区 / 区域 / 国家' -ForegroundColor Cyan
    if (-not (Test-Path $BackupPath)) {
        Write-Host '没有找到系统备份文件。' -ForegroundColor Red
        return 6
    }

    $backup = [IO.File]::ReadAllText($BackupPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $ok = $true

    try {
        if ($backup.timezone) {
            Set-TimeZone -Id $backup.timezone -ErrorAction Stop
            Write-Host ("[PASS] 时区 -> {0}" -f $backup.timezone) -ForegroundColor Green
        }
    } catch {
        Write-Host ("[FAIL] 时区：{0}" -f $_.Exception.Message) -ForegroundColor Red
        $ok = $false
    }

    try {
        if ($backup.culture) {
            Set-Culture $backup.culture -ErrorAction Stop
            Write-Host ("[PASS] 区域 -> {0}" -f $backup.culture) -ForegroundColor Green
        }
    } catch {
        Write-Host ("[FAIL] 区域：{0}" -f $_.Exception.Message) -ForegroundColor Red
        $ok = $false
    }

    try {
        if ($null -ne $backup.geoId) {
            Set-WinHomeLocation -GeoId ([int]$backup.geoId) -ErrorAction Stop
            Write-Host ("[PASS] 国家 -> GeoId {0}" -f $backup.geoId) -ForegroundColor Green
        }
    } catch {
        Write-Host ("[WARN] 国家：{0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }

    Write-Log 'restore' @{ ok = $ok; timezone = $backup.timezone; culture = $backup.culture }
    if ($ok) { return 0 } else { return 4 }
}

# ---------------------------------------------------------------------------
# 网络锁
# ---------------------------------------------------------------------------

function Invoke-LockInstall {
    if (-not (Test-Admin)) {
        Write-Host '安装网络锁需要管理员权限，正在请求提权...' -ForegroundColor Yellow
        return (Invoke-Elevated -ActionName 'lock-install')
    }

    Show-Banner
    Write-Host '安装网络锁（严格模式）' -ForegroundColor Cyan
    Write-Host '作用：只允许 Claude/Codex 访问 127.0.0.1 和 ::1，其余 IPv4/IPv6 出站全部阻断。' -ForegroundColor Yellow
    Write-Host '效果：WebRTC、QUIC、直连 DNS、遥测、自动更新都会被阻断；代理关闭时应用无法联网。' -ForegroundColor Yellow
    Write-Host '注意：更新 Store 应用前请先移除网络锁，否则更新可能失败。' -ForegroundColor Yellow
    if ($Force) {
        Write-Host '已按 -Force 确认安装。' -ForegroundColor Yellow
    } else {
        $answer = Read-Host '输入 INSTALL 继续'
        if ($answer -ne 'INSTALL') {
            Write-Host '已取消。' -ForegroundColor Yellow
            return 3
        }
    }

    Get-NetFirewallRule -DisplayName 'AI Guard - *' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue

    $targets = @()
    try {
        $claude = Get-AppInfo 'claude'
        $targets += @{ Name = 'Claude'; Path = $claude.ExePath }
    } catch {
        Write-Host ("[WARN] Claude：{0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
    try {
        $codex = Get-AppInfo 'codex'
        $targets += @{ Name = 'Codex'; Path = $codex.ExePath }
        $codexBackend = Join-Path $codex.Package.InstallLocation 'app\resources\codex.exe'
        if (Test-Path $codexBackend) {
            $targets += @{ Name = 'CodexBackend'; Path = $codexBackend }
        }
    } catch {
        Write-Host ("[WARN] Codex：{0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }

    $backendRoot = Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\bin'
    if (Test-Path $backendRoot) {
        $i = 0
        Get-ChildItem $backendRoot -Recurse -Filter 'codex.exe' -ErrorAction SilentlyContinue | ForEach-Object {
            $i++
            $targets += @{ Name = ("CodexBackend{0}" -f $i); Path = $_.FullName }
        }
    }

    if ($targets.Count -eq 0) {
        Write-Host '没有找到可加锁的应用。' -ForegroundColor Red
        return 2
    }

    foreach ($t in $targets) {
        $base = "AI Guard - $($t.Name)"
        New-NetFirewallRule -DisplayName "$base - IPv4" -Direction Outbound -Program $t.Path -Action Block -RemoteAddress @('0.0.0.0-126.255.255.255', '128.0.0.0-255.255.255.255') -Profile Any -Enabled True -ErrorAction Stop | Out-Null
        New-NetFirewallRule -DisplayName "$base - IPv6" -Direction Outbound -Program $t.Path -Action Block -RemoteAddress @('2000::/3', 'fc00::/7', 'fe80::/10') -Profile Any -Enabled True -ErrorAction Stop | Out-Null
        Write-Host ("[PASS] {0} -> {1}" -f $t.Name, $t.Path) -ForegroundColor Green
    }

    Write-Host '网络锁已安装。' -ForegroundColor Green
    Write-Log 'lock-install' @{ targets = @($targets | ForEach-Object { $_.Path }) }
    return 0
}

function Invoke-LockRemove {
    if (-not (Test-Admin)) {
        Write-Host '移除网络锁需要管理员权限，正在请求提权...' -ForegroundColor Yellow
        return (Invoke-Elevated -ActionName 'lock-remove')
    }

    Show-Banner
    $rules = @(Get-NetFirewallRule -DisplayName 'AI Guard - *' -ErrorAction SilentlyContinue)
    if ($rules.Count -eq 0) {
        Write-Host '没有安装网络锁。' -ForegroundColor Gray
        return 0
    }
    $rules | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    Write-Host ("已移除 {0} 条网络锁规则。" -f $rules.Count) -ForegroundColor Green
    Write-Log 'lock-remove' @{ count = $rules.Count }
    return 0
}

# ---------------------------------------------------------------------------
# 其他操作
# ---------------------------------------------------------------------------

function Invoke-TrustIp {
    Show-Banner
    Write-Host '记录当前出口地区' -ForegroundColor Cyan
    $proxyUrl = Resolve-ProxyUrl
    $ip = Get-IpInfo -Proxy $proxyUrl
    if (-not $ip) {
        Write-Host '无法通过代理读取 IP，请检查代理。' -ForegroundColor Red
        return 2
    }
    if ($ip.Country -ne $script:Config.expected.country -or $ip.Timezone -ne $script:Config.expected.timezone) {
        Write-Host ("当前 IP {0} · {1} · {2} 不符合要求。" -f $ip.Ip, $ip.Country, $ip.Timezone) -ForegroundColor Red
        return 2
    }
    Write-Host ("当前出口：{0} · {1} · {2}" -f $ip.Ip, (Get-RegionName $ip), $ip.Timezone) -ForegroundColor White
    if ($Force) {
        Write-Host '已按 -Force 接受当前地区。' -ForegroundColor Yellow
    } else {
        $answer = Read-Host '确认把当前国家与州/省设为可信地区？输入 TRUST 继续'
        if ($answer -ne 'TRUST') {
            Write-Host '已取消。' -ForegroundColor Yellow
            return 3
        }
    }
    $state = Get-State
    foreach ($key in @('claude', 'codex')) {
        $state.trustedIps[$key] = [pscustomobject]@{
            ip        = $ip.Ip
            country   = $ip.Country
            region    = $ip.Region
            regionKey = Get-RegionKey $ip
            city      = $ip.City
            timezone  = $ip.Timezone
            trustedAt = (Get-Date).ToString('o')
        }
    }
    Save-State -State $state
    Write-Log 'trust-region' @{ ip = $ip.Ip; country = $ip.Country; region = $ip.Region; timezone = $ip.Timezone }
    Write-Host '已更新可信地区。之后同地区换 IP 不需要再次确认。' -ForegroundColor Green
    return 0
}

function Invoke-RouteAction {
    param([string]$RouteAction)
    switch ($RouteAction) {
        'route-enable' { Enable-Routing }
        'route-disable' { Disable-Routing }
        'route-add' {
            $domain = Normalize-Domain $Domain
            $config = Get-Config
            $custom = @($config.routing.customDomains)
            if (@(Get-ProxyDomains) -contains $domain) { throw "$domain 在海外代理名单中；如需改动请编辑 rules\proxy.txt。" }
            if (@(Get-DirectDomains) -contains $domain) { throw "$domain 已在直连名单中。" }
            $config.routing.customDomains = @($custom + $domain | Sort-Object -Unique)
            Save-Config $config
            if ((Get-RoutingStatus).Enabled) { Enable-Routing }
            Write-Log 'route-add' @{ domain = $domain }
        }
        'route-remove' {
            $domain = Normalize-Domain $Domain
            $config = Get-Config
            $custom = @($config.routing.customDomains)
            if ($custom -notcontains $domain) { throw '只能移除自定义域名；内置域名可在 config.json 中调整。' }
            $config.routing.customDomains = @($custom | Where-Object { $_ -ne $domain })
            Save-Config $config
            if ((Get-RoutingStatus).Enabled) { Enable-Routing }
            Write-Log 'route-remove' @{ domain = $domain }
        }
    }
    return 0
}

function Invoke-ProxySave {
    $url = ConvertTo-ProxyUrl $ProxyUrl
    if (-not $url) { throw '代理地址无效。' }
    $uri = [Uri]$url
    if ($uri.Host -notin @('127.0.0.1', 'localhost', '::1')) { throw '为避免流量被转发到未知设备，只允许本机代理地址。' }
    if ($uri.Scheme -notin @('http', 'https')) { throw 'HTTP 代理端口应使用 http:// 或 https://。' }
    $config = Get-Config
    $config.proxy.url = $url
    Save-Config $config
    $envUrl = [string](Get-FailoverEnvProxyUrl -ActiveUrl $url)
    $envValues = @{}
    foreach ($name in @($script:FailoverEnvNames)) { $envValues[$name] = if ($envUrl) { $envUrl } else { $null } }
    Set-FailoverUserEnvironment -Values $envValues
    $settings = Get-InternetSettings
    if ((Get-RoutingStatus).Enabled) {
        Set-ItemProperty -Path $settings.Path -Name ProxyEnable -Value 1 -Type DWord
        Set-ItemProperty -Path $settings.Path -Name ProxyServer -Value ('{0}:{1}' -f $uri.Host, $uri.Port)
        Enable-Routing
    }
    Update-ProxyNotifications
    $githubBackup = Get-GithubBackup
    if ($githubBackup -and $githubBackup.active) { [void](Invoke-GithubOptimize) }
    Write-Log 'proxy-save' @{ proxy = $url; reachable = (Test-TcpPort -HostName $uri.Host -Port $uri.Port -TimeoutMs 1200) }
    return 0
}

function Test-RouteTarget {
    param([string]$Name, [string]$Url, [string]$Expected, [string]$Proxy, [string[]]$NoProxy)
    $uri = [Uri]$Url
    $systemRoute = 'UNKNOWN'
    try {
        $systemProxy = [System.Net.WebRequest]::GetSystemWebProxy()
        $resolved = $systemProxy.GetProxy($uri)
        $systemRoute = if ($resolved -eq $uri) { 'DIRECT' } else { 'PROXY' }
    } catch { }

    $oldNoProxy = $env:NO_PROXY
    $oldNoProxyLow = $env:no_proxy
    $env:NO_PROXY = ($NoProxy -join ',')
    $env:no_proxy = $env:NO_PROXY
    $code = ''
    try {
        $code = & $script:Curl -sS -o NUL --max-time 20 --proxy $Proxy -w '%{http_code}' $Url 2>$null
        $curlExit = $LASTEXITCODE
    } finally {
        $env:NO_PROXY = $oldNoProxy
        $env:no_proxy = $oldNoProxyLow
    }
    $actual = if ($systemRoute -ne 'UNKNOWN') { $systemRoute } elseif ($curlExit -eq 0) { $Expected } else { 'UNKNOWN' }
    return [pscustomobject]@{
        Name       = $Name
        Url        = $Url
        Expected   = $Expected
        SystemRoute = $systemRoute
        HttpCode   = [string]$code
        Reachable  = ($curlExit -eq 0)
        Ok         = ($systemRoute -eq $Expected -and $curlExit -eq 0)
    }
}

function Invoke-RouteTest {
    $routing = Get-RoutingStatus
    if (-not $routing.Enabled) { throw '请先启用智能分流，再执行测试。' }
    if (-not $routing.ProxyOk) { throw 'Veee 代理端口不可连接，请先启动 Veee。' }
    $domains = @(Get-DirectDomains)
    $noProxy = @(Get-NoProxyRules)
    $results = @(
        Test-RouteTarget -Name 'Kimi' -Url 'https://www.kimi.com/' -Expected 'DIRECT' -Proxy $routing.ProxyUrl -NoProxy $noProxy
        Test-RouteTarget -Name 'Baidu' -Url 'https://www.baidu.com/' -Expected 'DIRECT' -Proxy $routing.ProxyUrl -NoProxy $noProxy
        Test-RouteTarget -Name 'Claude' -Url 'https://claude.ai/' -Expected 'PROXY' -Proxy $routing.ProxyUrl -NoProxy $noProxy
    )
    $payload = [pscustomobject]@{
        At         = (Get-Date).ToString('o')
        Ok         = (@($results | Where-Object { -not $_.Ok }).Count -eq 0)
        Results    = $results
        Proxy      = $routing.ProxyUrl
        DirectDomains = $domains.Count
    }
    $json = $payload | ConvertTo-Json -Depth 7
    [IO.File]::WriteAllText($RouteTestPath, $json, (New-Object Text.UTF8Encoding $false))
    if ($StatusFile) { [IO.File]::WriteAllText($StatusFile, $json, (New-Object Text.UTF8Encoding $false)) }
    Write-Log 'route-test' @{ ok = $payload.Ok; kimi = $results[0].SystemRoute; claude = @($results | Where-Object Name -eq 'Claude')[0].SystemRoute }
    if ($payload.Ok) { return 0 } else { return 4 }
}

function Invoke-ShowLogs {
    if (Test-Path $LogPath) {
        Get-Content $LogPath -Tail 25 | ForEach-Object { Write-Host $_ }
    } else {
        Write-Host '暂无日志。' -ForegroundColor Gray
    }
    try { Start-Process explorer.exe $LogDir } catch { }
}

function Invoke-OpenConfig {
    Start-Process notepad.exe -ArgumentList $ConfigPath
}

function Get-AppIcon {
    param([string]$AppKey)
    try {
        $a = Get-AppInfo $AppKey
        return ($a.ExePath + ',0')
    } catch {
        return (Join-Path $env:SystemRoot 'System32\imageres.dll,109')
    }
}

function Invoke-InstallShortcuts {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $startMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
    $vbs = Join-Path $ScriptRoot 'AI 环境守卫.vbs'
    $icon = Join-Path $ScriptRoot 'app\aiguard.ico'
    if (-not (Test-Path $vbs)) {
        Write-Host ("缺少桌面启动器：{0}" -f $vbs) -ForegroundColor Red
        return 2
    }

    $legacy = @('AI 环境守卫', 'Claude 安全启动', 'Codex 安全启动', 'AI 环境体检', '系统对齐')
    foreach ($name in $legacy) {
        $path = Join-Path $desktop ($name + '.lnk')
        if (Test-Path $path) { Remove-Item $path -Force -ErrorAction SilentlyContinue }
    }
    $oldMenu = Join-Path $startMenu 'AI 环境守卫'
    if (Test-Path $oldMenu) { Remove-Item $oldMenu -Recurse -Force -ErrorAction SilentlyContinue }

    $ws = New-Object -ComObject WScript.Shell
    foreach ($dir in @($desktop, $startMenu)) {
        $lnk = Join-Path $dir 'AI 环境守卫.lnk'
        $sc = $ws.CreateShortcut($lnk)
        $sc.TargetPath = Join-Path $env:SystemRoot 'System32\wscript.exe'
        $sc.Arguments = '"' + $vbs + '"'
        $sc.WorkingDirectory = $ScriptRoot
        if (Test-Path $icon) { $sc.IconLocation = $icon + ',0' }
        $sc.Description = 'Veee 智能分流、Claude / Codex 安全启动与环境体检'
        $sc.WindowStyle = 1
        $sc.Save()
    }

    Write-Host '已创建单一入口：桌面与开始菜单的「AI 环境守卫」' -ForegroundColor Green
    return 0
}

# ---------------------------------------------------------------------------
# 菜单
# ---------------------------------------------------------------------------

function Show-Menu {
    while ($true) {
        Show-Banner
        $state = Get-State
        $trusted = $state.trustedIps['claude']
        $proxyUri = [Uri]$script:Config.proxy.url
        $proxyOk = Test-TcpPort -HostName $proxyUri.Host -Port $proxyUri.Port -TimeoutMs 800

        $proxyState = if ($proxyOk) { '在线' } else { '离线' }
        $proxyColor = if ($proxyOk) { 'Green' } else { 'Red' }
        Write-Host ("代理 {0}：{1}" -f $script:Config.proxy.url, $proxyState) -ForegroundColor $proxyColor

        if ($trusted) {
            Write-Host ("可信地区：{0}（最近 IP {1}）" -f $(if ($trusted.region) { "$($trusted.region), $($trusted.country)" } else { $trusted.country }), $trusted.ip) -ForegroundColor Gray
        } else {
            Write-Host '可信地区：尚未记录' -ForegroundColor Yellow
        }

        Write-Host ("系统时区：{0}    系统区域：{1}" -f (Get-TimeZone).Id, (Get-Culture).Name) -ForegroundColor Gray
        Write-Host ''
        Write-Host '  1. 启动 Claude 桌面端（安全模式）' -ForegroundColor White
        Write-Host '  2. 启动 Codex 桌面端（安全模式）' -ForegroundColor White
        Write-Host '  3. 环境体检' -ForegroundColor White
        Write-Host '  4. 系统对齐（时区/区域，需管理员）' -ForegroundColor White
        Write-Host '  5. 恢复系统时区/区域' -ForegroundColor DarkGray
        Write-Host '  6. 安装网络锁（严格模式，需管理员）' -ForegroundColor White
        Write-Host '  7. 移除网络锁' -ForegroundColor DarkGray
        Write-Host '  8. 记录当前可信地区（跨地区后使用）' -ForegroundColor White
        Write-Host '  9. 查看最近日志' -ForegroundColor DarkGray
        Write-Host '  c. 打开配置文件' -ForegroundColor DarkGray
        Write-Host '  0. 退出' -ForegroundColor DarkGray
        Write-Host ''

        $choice = Read-Host '请选择'
        switch ($choice.Trim().ToLower()) {
            '1' { [void](Invoke-Launch -AppKey 'claude'); Read-Host '按 Enter 返回菜单' }
            '2' { [void](Invoke-Launch -AppKey 'codex'); Read-Host '按 Enter 返回菜单' }
            '3' { [void](Invoke-Doctor); Read-Host '按 Enter 返回菜单' }
            '4' { [void](Invoke-Align); Read-Host '按 Enter 返回菜单' }
            '5' { [void](Invoke-Restore); Read-Host '按 Enter 返回菜单' }
            '6' { [void](Invoke-LockInstall); Read-Host '按 Enter 返回菜单' }
            '7' { [void](Invoke-LockRemove); Read-Host '按 Enter 返回菜单' }
            '8' { [void](Invoke-TrustIp); Read-Host '按 Enter 返回菜单' }
            '9' { Invoke-ShowLogs; Read-Host '按 Enter 返回菜单' }
            'c' { Invoke-OpenConfig }
            '0' { return }
            default {
                Write-Host '无效选项。' -ForegroundColor Yellow
                Start-Sleep -Seconds 1
            }
        }
    }
}

# ---------------------------------------------------------------------------
# 入口
# ---------------------------------------------------------------------------

. (Join-Path $ScriptRoot 'modules\FailoverRelay.ps1')
. (Join-Path $ScriptRoot 'modules\ProxyFailover.ps1')
. (Join-Path $ScriptRoot 'modules\ConnectionGuard.ps1')

if ($MyInvocation.InvocationName -eq '.') { return }

. (Join-Path $ScriptRoot 'modules\GitHub.ps1')

Initialize-Dirs

try {
    $script:Config = Get-Config
} catch {
    Write-Host ("无法读取配置：{0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}

if (-not (Test-Path $Curl)) {
    Write-Host ("缺少 curl.exe：{0}" -f $Curl) -ForegroundColor Red
    exit 1
}

try {
    switch ($Action) {
        'menu' {
            Show-Menu
            exit 0
        }
        'launch' {
            $code = Invoke-Launch -AppKey $App
            if ($PauseOnExit -and -not $NonInteractive) { Write-Host ''; Read-Host '按 Enter 关闭' }
            exit $code
        }
        'doctor' {
            $code = Invoke-Doctor
            if ($PauseOnExit -and -not $NonInteractive) { Read-Host '按 Enter 关闭' }
            exit $code
        }
        'status' {
            exit (Invoke-Status)
        }
        'align' {
            $code = Invoke-Align
            if ($PauseOnExit -and -not $NonInteractive) { Read-Host '按 Enter 关闭' }
            exit $code
        }
        'restore' {
            $code = Invoke-Restore
            if ($PauseOnExit -and -not $NonInteractive) { Read-Host '按 Enter 关闭' }
            exit $code
        }
        'lock-install' {
            $code = Invoke-LockInstall
            if ($PauseOnExit -and -not $NonInteractive) { Read-Host '按 Enter 关闭' }
            exit $code
        }
        'lock-remove' {
            $code = Invoke-LockRemove
            if ($PauseOnExit -and -not $NonInteractive) { Read-Host '按 Enter 关闭' }
            exit $code
        }
        'trust-ip' {
            $code = Invoke-TrustIp
            if ($PauseOnExit -and -not $NonInteractive) { Read-Host '按 Enter 关闭' }
            exit $code
        }
        'trust-region' {
            $code = Invoke-TrustIp
            if ($PauseOnExit -and -not $NonInteractive) { Read-Host '按 Enter 关闭' }
            exit $code
        }
        'route-enable' { exit (Invoke-RouteAction 'route-enable') }
        'route-disable' { exit (Invoke-RouteAction 'route-disable') }
        'route-add' { exit (Invoke-RouteAction 'route-add') }
        'route-remove' { exit (Invoke-RouteAction 'route-remove') }
        'route-test' { exit (Invoke-RouteTest) }
        'proxy-save' { exit (Invoke-ProxySave) }
        'proxy-ensure' { exit (Invoke-ProxyEnsureAction) }
        'proxy-status' { exit (Invoke-ProxyStatusAction) }
        'proxy-restore' {
            Restore-ProxyFailoverSettings
            exit 0
        }
        'proxy-watch-install' { exit (Invoke-ProxyWatchInstall) }
        'proxy-watch-remove' { exit (Invoke-ProxyWatchRemove) }
        'relay' { exit (Invoke-FailoverRelay) }
        'watchdog' { exit (Invoke-ConnectionGuard) }
        'kill-switch-install' { exit (Invoke-KillSwitchInstall) }
        'kill-switch-remove' { exit (Invoke-KillSwitchRemove) }
        'kill-switch-status' { exit (Invoke-KillSwitchStatusAction) }
        'github-optimize' { exit (Invoke-GithubOptimize) }
        'github-test' { exit (Invoke-GithubTest) }
        'github-restore' { exit (Invoke-GithubRestore) }
        'logs' {
            Invoke-ShowLogs
            if ($PauseOnExit -and -not $NonInteractive) { Read-Host '按 Enter 关闭' }
            exit 0
        }
        'install-shortcuts' {
            $code = Invoke-InstallShortcuts
            if ($PauseOnExit -and -not $NonInteractive) { Read-Host '按 Enter 关闭' }
            exit $code
        }
        'open-config' {
            Invoke-OpenConfig
            exit 0
        }
        default {
            Show-Menu
            exit 0
        }
    }
} catch {
    Write-Host ''
    Write-Host ("发生错误：{0}" -f $_.Exception.Message) -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    Write-Log 'fatal' @{ action = $Action; error = $_.Exception.Message }
    if ($PauseOnExit -and -not $NonInteractive) { Read-Host '按 Enter 关闭' }
    exit 1
}
