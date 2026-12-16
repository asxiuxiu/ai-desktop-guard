#requires -Version 5.1
# 通用代理容错：自动发现本机回环代理、实测出口、地区匹配、Clash 节点自动切换、
# 全挂时直连兜底（清空代理变量与系统代理），代理恢复后自动写回全部配置。

$script:FailoverEnvNames = @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY')
$script:FailoverProxyProcessPattern = 'veee|clash|verge|mihomo|sing-?box|xray|v2ray|hiddify|nekoray|nekobox|shadowsocks|ss-local|trojan|naive|juicity|tuic|wireproxy|privoxy|gost|proxifier|surge|karing|flclash|clashmi|v2rayn|qv2ray'

function Set-FailoverUserEnvironment {
    param([hashtable]$Values)
    if (-not $Values) { return }
    $regPath = 'HKCU:\Environment'
    foreach ($name in @($Values.Keys)) {
        $value = $Values[$name]
        if ($null -eq $value -or [string]$value -eq '') {
            Remove-ItemProperty -Path $regPath -Name $name -ErrorAction SilentlyContinue
        } else {
            Set-ItemProperty -Path $regPath -Name $name -Value ([string]$value) -Type String
        }
    }
    if (-not ('GuardEnvBroadcast' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class GuardEnvBroadcast {
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    private static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
    public static void Broadcast() {
        UIntPtr result;
        SendMessageTimeout(new IntPtr(0xffff), 0x001A, UIntPtr.Zero, "Environment", 0x0002, 1000, out result);
    }
}
"@
    }
    try { [GuardEnvBroadcast]::Broadcast() } catch { }
}

function Get-FailoverEnvProxyUrl {
    param([string]$ActiveUrl = '')
    if (Get-Command Get-FailoverRelayUrl -ErrorAction SilentlyContinue) {
        $relayUrl = Get-FailoverRelayUrl
        if ($relayUrl -and (Get-Command Test-FailoverRelayAlive -ErrorAction SilentlyContinue)) {
            $relayPort = if (Get-Command Get-FailoverRelayPort -ErrorAction SilentlyContinue) { Get-FailoverRelayPort } else { 0 }
            if ((Test-FailoverRelayAlive -Port $relayPort -TimeoutMs 250)) { return $relayUrl }
        }
    }
    return $ActiveUrl
}

function Get-ProxyFailoverStatePath {
    if (-not $StateDir) { throw 'StateDir 未初始化。' }
    return (Join-Path $StateDir 'proxy-failover.json')
}

function Get-ProxyFailoverBackupPath {
    if (-not $StateDir) { throw 'StateDir 未初始化。' }
    return (Join-Path $StateDir 'proxy-failover-backup.json')
}

function Read-FailoverJsonFile {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return $null }
    try {
        return ([IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) | ConvertFrom-Json)
    } catch { return $null }
}

function Write-FailoverJsonFile {
    param([string]$Path, $Data)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $json = $Data | ConvertTo-Json -Depth 8
    $tmp = $Path + '.tmp'
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding $false))
    Move-Item -Path $tmp -Destination $Path -Force
}

# ---------------------------------------------------------------------------
# 配置、状态、备份
# ---------------------------------------------------------------------------

function Get-FailoverSettings {
    $defaults = [ordered]@{
        Enabled                = $true
        RequireRegionMatch     = $true
        AllowRegionMismatch    = $false
        ClashAutoSelect        = $true
        ProbeTimeoutSec        = 12
        ThrottleSeconds        = 15
        WatchIntervalMinutes   = 2
        LocalProxyPort         = 15239
        PreferTools            = @('Veee', 'Clash Verge')
        ClashRegionNodePattern = '洛杉磯|洛杉矶|Los Angeles|California|加州|美国|美國|\bUS\b|United States'
        ExtraCandidates        = @()
    }
    $source = $null
    if ($script:Config -and $script:Config.PSObject.Properties['failover']) { $source = $script:Config.failover }
    if ($source) {
        foreach ($key in @($defaults.Keys)) {
            $prop = $source.PSObject.Properties[$key]
            if ($prop -and $null -ne $prop.Value) {
                if ($prop.Value -is [bool]) { $defaults[$key] = [bool]$prop.Value }
                elseif ($prop.Value -is [int] -or $prop.Value -is [long] -or $prop.Value -is [double]) { $defaults[$key] = $prop.Value }
                elseif ($prop.Value -is [array]) { $defaults[$key] = @($prop.Value) }
                else { $defaults[$key] = [string]$prop.Value }
            }
        }
    }
    return [pscustomobject]$defaults
}

function Get-ProxyFailoverState {
    $defaults = [ordered]@{
        updatedAt           = ''
        lastProbeAt         = ''
        mode                = 'unknown'
        failOpen            = $false
        activeUrl           = ''
        activeTool          = ''
        activeCountry       = ''
        activeRegion        = ''
        activeIp            = ''
        lastKnownUrl        = ''
        lastSwitchAt        = ''
        lastSwitchFrom      = ''
        reason              = ''
        candidates          = @()
        discoveredEndpoints = @()
        clash               = $null
        githubWasOptimized  = $false
    }
    $path = Get-ProxyFailoverStatePath
    $obj = Read-FailoverJsonFile -Path $path
    if ($null -eq $obj) { return [pscustomobject]$defaults }
    foreach ($key in @($defaults.Keys)) {
        $prop = $obj.PSObject.Properties[$key]
        if ($null -eq $prop) {
            $obj | Add-Member -NotePropertyName $key -NotePropertyValue $defaults[$key] -Force
        } elseif ($null -eq $prop.Value -and $defaults[$key] -is [array]) {
            $obj.$key = @()
        }
    }
    return $obj
}

function Save-ProxyFailoverState {
    param($FailState)
    Write-FailoverJsonFile -Path (Get-ProxyFailoverStatePath) -Data $FailState
}

function Ensure-ProxyFailoverBackup {
    $path = Get-ProxyFailoverBackupPath
    if (Test-Path $path) { return (Read-FailoverJsonFile -Path $path) }
    $envValues = [ordered]@{}
    foreach ($name in @($script:FailoverEnvNames)) {
        $envValues[$name] = [Environment]::GetEnvironmentVariable($name, 'User')
    }
    $settings = Get-InternetSettings
    $configUrl = ''
    if ($script:Config -and $script:Config.proxy) { $configUrl = [string]$script:Config.proxy.url }
    $backup = [ordered]@{
        capturedAt  = (Get-Date).ToString('o')
        env         = $envValues
        system      = [ordered]@{
            ProxyEnable   = [int]$settings.ProxyEnable
            ProxyServer   = [string]$settings.ProxyServer
            ProxyOverride = [string]$settings.ProxyOverride
            AutoConfigUrl = [string]$settings.AutoConfigUrl
        }
        configUrl   = $configUrl
    }
    Write-FailoverJsonFile -Path $path -Data $backup
    return [pscustomobject]$backup
}

function Get-ProxyFailoverStatus {
    $settings = Get-FailoverSettings
    $state = Get-ProxyFailoverState
    $configured = ''
    if ($script:Config -and $script:Config.proxy) { $configured = [string]$script:Config.proxy.url }
    $label = if ($state.mode -eq 'proxy' -and $state.activeTool) { [string]$state.activeTool } elseif ($state.failOpen) { '直连兜底' } else { '—' }
    return [ordered]@{
        enabled            = [bool]$settings.Enabled
        mode               = [string]$state.mode
        failOpen           = [bool]$state.failOpen
        activeUrl          = [string]$state.activeUrl
        activeTool         = $label
        activeCountry      = [string]$state.activeCountry
        activeRegion       = [string]$state.activeRegion
        activeIp           = [string]$state.activeIp
        attemptedUrl       = $configured
        lastProbeAt        = [string]$state.lastProbeAt
        updatedAt          = [string]$state.updatedAt
        lastSwitchAt       = [string]$state.lastSwitchAt
        lastSwitchFrom     = [string]$state.lastSwitchFrom
        reason             = [string]$state.reason
        githubWasOptimized = [bool]$state.githubWasOptimized
        candidates         = @($state.candidates)
        clash              = $state.clash
        discoveredEndpoints = @($state.discoveredEndpoints)
        relayUrl           = if (Get-Command Get-FailoverRelayUrl -ErrorAction SilentlyContinue) { Get-FailoverRelayUrl } else { '' }
        relayAlive         = if (Get-Command Test-FailoverRelayAlive -ErrorAction SilentlyContinue) { [bool](Test-FailoverRelayAlive -TimeoutMs 250) } else { $false }
    }
}

# ---------------------------------------------------------------------------
# 解析纯函数
# ---------------------------------------------------------------------------

function Test-LoopbackProxyUrl {
    param([string]$Value)
    $url = ConvertTo-ProxyUrl $Value
    if (-not $url) { return $null }
    try { $uri = [Uri]$url } catch { return $null }
    if ($uri.Scheme -notin @('http')) { return $null }
    $hostName = $uri.Host.ToLowerInvariant()
    if ($hostName -in @('localhost', '::1')) { $hostName = '127.0.0.1' }
    if ($hostName -notin @('127.0.0.1')) { return $null }
    if ($uri.Port -le 0) { return $null }
    return [pscustomobject]@{
        Host = '127.0.0.1'
        Port = $uri.Port
        Url  = ('http://127.0.0.1:{0}' -f $uri.Port)
        Key  = ('127.0.0.1:{0}' -f $uri.Port)
    }
}

function ConvertFrom-ClashConfigText {
    param([string]$Text)
    if (-not $Text) { return $null }
    $read = {
        param([string]$Pattern)
        $m = [regex]::Match($Text, $Pattern)
        if ($m.Success) { return $m.Groups[1].Value.Trim().Trim('"').Trim("'") }
        return ''
    }
    $mixed = & $read '(?m)^\s*mixed-port:\s*[''"]?(\d+)'
    $httpPort = & $read '(?m)^\s*port:\s*[''"]?(\d+)'
    $socks = & $read '(?m)^\s*socks-port:\s*[''"]?(\d+)'
    $pipe = & $read '(?m)^\s*external-controller-pipe:\s*[''"]?([^\r\n''"#]+)'
    $controller = & $read '(?m)^\s*external-controller:\s*[''"]?([^\r\n''"#]+)'
    $secret = & $read '(?m)^\s*secret:\s*[''"]?([^\r\n''"#]+)'
    return [pscustomobject]@{
        MixedPort  = if ($mixed) { [int]$mixed } else { 0 }
        HttpPort   = if ($httpPort) { [int]$httpPort } else { 0 }
        SocksPort  = if ($socks) { [int]$socks } else { 0 }
        Pipe       = $pipe.Trim()
        Controller = $controller.Trim()
        Secret     = $secret.Trim()
    }
}

function Get-ProxyToolLabel {
    param([string]$ProcessName)
    if (-not $ProcessName) { return '本机代理' }
    $name = $ProcessName.ToLowerInvariant()
    if ($name -match '^veee') { return 'Veee' }
    if ($name -match 'clash|verge|mihomo|flclash|clashmi') { return 'Clash Verge' }
    if ($name -match 'sing-?box') { return 'sing-box' }
    if ($name -match 'xray|v2ray') { return 'Xray / v2ray' }
    if ($name -match 'shadowsocks|ss-local') { return 'Shadowsocks' }
    return $ProcessName
}

function Get-LoopbackListeners {
    $listeners = New-Object System.Collections.ArrayList
    $lines = @()
    try { $lines = @(& netstat.exe -ano -p tcp 2>$null) } catch { $lines = @() }
    $seen = @{}
    $processCache = @{}
    foreach ($line in $lines) {
        if ($line -notmatch '^\s*TCP\s+(.+):(\d+)\s+\S+\s+LISTENING\s+(\d+)\s*$') { continue }
        $address = $Matches[1].Trim().TrimStart('[').TrimEnd(']')
        $port = [int]$Matches[2]
        $procId = [int]$Matches[3]
        if ($port -lt 1024) { continue }
        if ($address -notin @('127.0.0.1', '0.0.0.0', '::1', '::')) { continue }
        $key = '{0}:{1}' -f $procId, $port
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        if (-not $processCache.ContainsKey($procId)) {
            $procName = ''
            $procPath = ''
            try {
                $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
                if ($proc) { $procName = [string]$proc.ProcessName; try { $procPath = [string]$proc.Path } catch { } }
            } catch { }
            $processCache[$procId] = [pscustomobject]@{ Name = $procName; Path = $procPath }
        }
        $info = $processCache[$procId]
        if (-not $info.Name) { continue }
        [void]$listeners.Add([pscustomobject]@{
            Address     = $address
            Port        = $port
            Pid         = $procId
            ProcessName = $info.Name
            Path        = $info.Path
        })
    }
    return @($listeners)
}

function Get-ClashInstances {
    $appData = [Environment]::GetFolderPath('ApplicationData')
    $userHome = [Environment]::GetFolderPath('UserProfile')
    $dirs = @(
        (Join-Path $appData 'io.github.clash-verge-rev.clash-verge-rev'),
        (Join-Path $appData 'clash-verge'),
        (Join-Path $userHome '.config\clash'),
        (Join-Path $userHome '.config\mihomo')
    ) | Select-Object -Unique
    $instances = New-Object System.Collections.ArrayList
    foreach ($dir in $dirs) {
        if (-not (Test-Path $dir)) { continue }
        $files = @(
            (Join-Path $dir 'clash-verge.yaml'),
            (Join-Path $dir 'config.yaml'),
            (Join-Path $dir 'mihomo.yaml')
        )
        $merged = [ordered]@{ MixedPort = 0; HttpPort = 0; SocksPort = 0; Pipe = ''; Controller = ''; Secret = '' }
        $foundFile = ''
        foreach ($file in $files) {
            if (-not (Test-Path $file)) { continue }
            $text = ''
            try { $text = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) } catch { continue }
            $parsed = ConvertFrom-ClashConfigText -Text $text
            if (-not $parsed) { continue }
            if (-not $foundFile) { $foundFile = $file }
            if ($merged.MixedPort -eq 0 -and $parsed.MixedPort -gt 0) { $merged.MixedPort = $parsed.MixedPort }
            if ($merged.HttpPort -eq 0 -and $parsed.HttpPort -gt 0) { $merged.HttpPort = $parsed.HttpPort }
            if ($merged.SocksPort -eq 0 -and $parsed.SocksPort -gt 0) { $merged.SocksPort = $parsed.SocksPort }
            if (-not $merged.Pipe -and $parsed.Pipe) { $merged.Pipe = $parsed.Pipe }
            if (-not $merged.Controller -and $parsed.Controller) { $merged.Controller = $parsed.Controller }
            if (-not $merged.Secret -and $parsed.Secret) { $merged.Secret = $parsed.Secret }
        }
        if (-not $foundFile -or ($merged.MixedPort + $merged.HttpPort + $merged.SocksPort) -eq 0) { continue }
        $tool = if ($dir -match 'clash-verge') { 'Clash Verge' } else { 'Clash' }
        [void]$instances.Add([pscustomobject]@{
            Tool         = $tool
            Dir          = $dir
            ConfigPath   = $foundFile
            MixedPort    = [int]$merged.MixedPort
            HttpPort     = [int]$merged.HttpPort
            SocksPort    = [int]$merged.SocksPort
            Pipe         = [string]$merged.Pipe
            Controller   = [string]$merged.Controller
            Secret       = [string]$merged.Secret
            Port         = if ($merged.MixedPort -gt 0) { [int]$merged.MixedPort } elseif ($merged.HttpPort -gt 0) { [int]$merged.HttpPort } else { 0 }
        })
    }
    return @($instances)
}

function New-FailoverCandidate {
    param(
        [string]$Url,
        [string]$Tool = '本机代理',
        [string]$Source = '',
        [string]$ProcessName = '',
        [string]$SocksUrl = '',
        [string]$Protocol = 'http'
    )
    $info = Test-LoopbackProxyUrl $Url
    if (-not $info) { return $null }
    if (Get-Command Get-FailoverRelayPort -ErrorAction SilentlyContinue) {
        $relayPort = Get-FailoverRelayPort
        if ($relayPort -gt 0 -and [int]$info.Port -eq $relayPort) { return $null }
    }
    return [pscustomobject]@{
        Url         = $info.Url
        Host        = $info.Host
        Port        = $info.Port
        Key         = $info.Key
        Tool        = $Tool
        Source      = $Source
        ProcessName = $ProcessName
        SocksUrl    = $SocksUrl
        Protocol    = $Protocol
    }
}

function Get-LocalProxyCandidates {
    param($Settings, $Config, $FailState)
    $map = [ordered]@{}
    $add = {
        param($Candidate)
        if (-not $Candidate) { return }
        if (-not $map.Contains($Candidate.Key)) { $map[$Candidate.Key] = $Candidate; return }
        $existing = $map[$Candidate.Key]
        if ($Candidate.Source -in @('process', 'clash-config') -and $existing.Source -in @('config', 'state', 'env', 'system')) {
            $existing.Tool = $Candidate.Tool
            $existing.Source = $Candidate.Source
            $existing.ProcessName = $Candidate.ProcessName
            if ($Candidate.SocksUrl) { $existing.SocksUrl = $Candidate.SocksUrl }
        }
    }

    if ($Config -and $Config.proxy) {
        [void](& $add (New-FailoverCandidate -Url ([string]$Config.proxy.url) -Tool '已配置代理' -Source 'config'))
    }
    if ($FailState) {
        if ($FailState.activeUrl) {
            [void](& $add (New-FailoverCandidate -Url ([string]$FailState.activeUrl) -Tool $(if ($FailState.activeTool) { [string]$FailState.activeTool } else { '当前代理' }) -Source 'state'))
        }
        foreach ($known in @($FailState.discoveredEndpoints)) {
            if ($known -and $known.url) {
                [void](& $add (New-FailoverCandidate -Url ([string]$known.url) -Tool $(if ($known.tool) { [string]$known.tool } else { '已发现代理' }) -Source 'discovered'))
            }
        }
    }
    if ($Settings -and $Settings.ExtraCandidates) {
        foreach ($extra in @($Settings.ExtraCandidates)) {
            [void](& $add (New-FailoverCandidate -Url ([string]$extra) -Tool '手动候选' -Source 'extra'))
        }
    }
    foreach ($envName in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY')) {
        $value = [Environment]::GetEnvironmentVariable($envName, 'Process')
        if (-not $value) { $value = [Environment]::GetEnvironmentVariable($envName, 'User') }
        [void](& $add (New-FailoverCandidate -Url ([string]$value) -Tool '代理环境变量' -Source 'env'))
    }
    try {
        $sys = Get-InternetSettings
        if ($sys -and $sys.ProxyServer) {
            $sysInfo = Test-LoopbackProxyUrl ([string]$sys.ProxyServer)
            if ($sysInfo) { [void](& $add (New-FailoverCandidate -Url $sysInfo.Url -Tool '系统代理' -Source 'system')) }
        }
    } catch { }

    $clashInstances = @(Get-ClashInstances)
    foreach ($inst in $clashInstances) {
        $port = if ($inst.Port -gt 0) { [int]$inst.Port } else { 0 }
        if ($port -gt 0) {
            [void](& $add (New-FailoverCandidate -Url ('http://127.0.0.1:{0}' -f $port) -Tool $inst.Tool -Source 'clash-config' -SocksUrl ('socks5://127.0.0.1:{0}' -f $port)))
        }
    }

    $listeners = @(Get-LoopbackListeners)
    foreach ($listener in $listeners) {
        if ($listener.ProcessName -notmatch $script:FailoverProxyProcessPattern) { continue }
        $label = Get-ProxyToolLabel $listener.ProcessName
        [void](& $add (New-FailoverCandidate -Url ('http://127.0.0.1:{0}' -f $listener.Port) -Tool $label -Source 'process' -ProcessName $listener.ProcessName))
    }

    $candidatePorts = @{}
    foreach ($c in @($map.Values)) { $candidatePorts[[int]$c.Port] = $true }
    $unknown = New-Object System.Collections.ArrayList
    $systemRoot = $env:SystemRoot
    foreach ($listener in $listeners) {
        if ($candidatePorts.ContainsKey([int]$listener.Port)) { continue }
        if ($listener.Path -and $systemRoot -and $listener.Path.StartsWith($systemRoot, [StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($listener.ProcessName -match '^(System|Idle|svchost|lsass|services|wininit|spoolsv|explorer|SearchIndexer|MsMpEng|SecurityHealthService)$') { continue }
        [void]$unknown.Add($listener)
    }

    return [pscustomobject]@{
        Candidates     = @($map.Values)
        ClashInstances = $clashInstances
        UnknownListeners = @($unknown)
    }
}

function Get-UnknownLoopbackCandidates {
    param($Discovery, $Settings)
    $knownPorts = @{}
    foreach ($c in @($Discovery.Candidates)) { $knownPorts[[int]$c.Port] = $true }
    $pacPort = 0
    if ($script:Config -and $script:Config.routing -and $script:Config.routing.pacPort) { $pacPort = [int]$script:Config.routing.pacPort }
    $controllerPorts = @{}
    foreach ($inst in @($Discovery.ClashInstances)) {
        if ($inst.Controller -match ':(\d+)$') { $controllerPorts[[int]$Matches[1]] = $true }
        if ($inst.SocksPort -gt 0) { $knownPorts[[int]$inst.SocksPort] = $true }
    }
    $result = New-Object System.Collections.ArrayList
    foreach ($listener in @($Discovery.UnknownListeners)) {
        if ($knownPorts.ContainsKey([int]$listener.Port)) { continue }
        if ($pacPort -gt 0 -and $listener.Port -eq $pacPort) { continue }
        if ($controllerPorts.ContainsKey([int]$listener.Port)) { continue }
        $candidate = New-FailoverCandidate -Url ('http://127.0.0.1:{0}' -f $listener.Port) -Tool ('{0}（自动发现）' -f (Get-ProxyToolLabel $listener.ProcessName)) -Source 'scan' -ProcessName $listener.ProcessName
        if ($candidate) { [void]$result.Add($candidate) }
        if ($result.Count -ge 24) { break }
    }
    return @($result)
}

function ConvertFrom-FailoverGeoJson {
    param([string]$Raw, [string]$Source = 'ipwho')
    if (-not $Raw) { return $null }
    try { $obj = $Raw | ConvertFrom-Json } catch { return $null }
    if ($null -eq $obj) { return $null }
    if ($Source -eq 'ipwho') {
        if ($obj.PSObject.Properties['success'] -and $obj.success -eq $false) { return $null }
        $country = [string]$obj.country_code
        $ip = [string]$obj.ip
        $region = [string]$obj.region
        $city = [string]$obj.city
        $tz = ''
        if ($obj.timezone) {
            if ($obj.timezone -is [string]) { $tz = [string]$obj.timezone } elseif ($obj.timezone.id) { $tz = [string]$obj.timezone.id }
        }
        $org = ''
        if ($obj.connection -and $obj.connection.isp) { $org = [string]$obj.connection.isp }
    } else {
        $country = [string]$obj.country
        $ip = [string]$obj.ip
        $region = [string]$obj.region
        $city = [string]$obj.city
        $tz = [string]$obj.timezone
        $org = if ($obj.org) { [string]$obj.org } else { '' }
    }
    if (-not $ip -or -not $country) { return $null }
    return [pscustomobject]@{
        Ip       = $ip
        Country  = $country.ToUpperInvariant()
        Region   = $region
        City     = $city
        Timezone = $tz
        Org      = $org
    }
}

function Get-FailoverRegionPolicy {
    param($Config = $script:Config, [string[]]$TrustedRegions = $null)
    $country = 'US'
    $timezone = 'America/Los_Angeles'
    $regions = @()
    if ($Config) {
        if ($Config.expected) {
            if ($Config.expected.country) { $country = [string]$Config.expected.country }
            if ($Config.expected.timezone) { $timezone = [string]$Config.expected.timezone }
        }
        if ($Config.PSObject.Properties['failover'] -and $Config.failover -and $Config.failover.PSObject.Properties['allowedRegions']) {
            $regions += @($Config.failover.allowedRegions | Where-Object { $_ })
        }
    }
    if ($null -ne $TrustedRegions) {
        $regions += @($TrustedRegions | Where-Object { $_ })
    } else {
        try {
            $state = Get-State
            foreach ($key in @('claude', 'codex')) {
                $trusted = $state.trustedIps[$key]
                if (-not $trusted) { continue }
                $trustedCountry = [string]$trusted.country
                if ($trustedCountry -and $trustedCountry -ne $country) { continue }
                if ($trusted.region) { $regions += [string]$trusted.region }
                elseif ($trusted.regionKey -and $trusted.regionKey -match '\|(.+)$') { $regions += [string]$Matches[1] }
            }
        } catch { }
    }
    $clean = @($regions | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Sort-Object -Unique)
    return [pscustomobject]@{
        Country  = $country.ToUpperInvariant()
        Regions  = $clean
        Timezone = $timezone
    }
}

function Test-FailoverRegionMatch {
    param($Geo, $Policy)
    if (-not $Geo -or -not $Policy) { return $false }
    if ([string]$Geo.Country -ne [string]$Policy.Country) { return $false }
    $regions = @($Policy.Regions | Where-Object { $_ })
    if ($regions.Count -gt 0) {
        foreach ($region in $regions) {
            if ([string]$Geo.Region -and [string]$Geo.Region -ieq [string]$region) { return $true }
        }
        return $false
    }
    if ($Policy.Timezone) { return ([string]$Geo.Timezone -eq [string]$Policy.Timezone) }
    return $true
}

# ---------------------------------------------------------------------------
# 并行探测
# ---------------------------------------------------------------------------

function ConvertTo-FailoverArg {
    param([string]$Value)
    if ($null -eq $Value -or $Value -eq '') { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    return '"' + ($Value -replace '"', '\"') + '"'
}

function Invoke-FailoverCurlBatch {
    param([object[]]$Requests, [int]$TimeoutSec = 12, [int]$ConnectTimeoutSec = 6)
    if (-not $Requests -or $Requests.Count -eq 0) { return @{} }
    if (-not (Test-Path $Curl)) { throw "curl.exe 不存在：$Curl" }
    $pending = New-Object System.Collections.ArrayList
    foreach ($req in $Requests) {
        $curlArgs = @('-sS', '--ssl-no-revoke', '--connect-timeout', "$ConnectTimeoutSec", '--max-time', "$TimeoutSec", '--proxy', [string]$req.Proxy, '-w', "`n%{http_code}|%{time_total}", [string]$req.Url)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Curl
        $psi.Arguments = (@($curlArgs | ForEach-Object { ConvertTo-FailoverArg ([string]$_) }) -join ' ')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
        try {
            $process = [System.Diagnostics.Process]::Start($psi)
            $outTask = $process.StandardOutput.ReadToEndAsync()
            $errTask = $process.StandardError.ReadToEndAsync()
            [void]$pending.Add([pscustomobject]@{
                Id       = [string]$req.Id
                Process  = $process
                OutTask  = $outTask
                ErrTask  = $errTask
                WaitMs   = ($TimeoutSec + 3) * 1000
            })
        } catch {
            [void]$pending.Add([pscustomobject]@{ Id = [string]$req.Id; Process = $null; Error = $_.Exception.Message })
        }
    }
    $result = @{}
    foreach ($item in $pending) {
        if (-not $item.Process) {
            $result[$item.Id] = [pscustomobject]@{ Ok = $false; StatusCode = 0; TimeSeconds = 0; Body = ''; Error = [string]$item.Error }
            continue
        }
        $timedOut = $false
        try {
            if (-not $item.Process.WaitForExit($item.WaitMs)) {
                $timedOut = $true
                try { $item.Process.Kill() } catch { }
            }
        } catch { $timedOut = $true }
        $raw = ''
        try { $raw = [string]$item.OutTask.GetAwaiter().GetResult() } catch { $raw = '' }
        try { [void]$item.ErrTask.GetAwaiter().GetResult() } catch { }
        try { $item.Process.Dispose() } catch { }
        $text = $raw.TrimEnd()
        $body = ''
        $meta = ''
        $idx = $text.LastIndexOf("`n")
        if ($idx -ge 0) {
            $body = $text.Substring(0, $idx)
            $meta = $text.Substring($idx + 1).Trim()
        } else {
            $meta = $text.Trim()
        }
        $code = 0
        $seconds = 0.0
        $parts = $meta.Split('|')
        if ($parts.Length -ge 2) {
            [void][int]::TryParse($parts[0].Trim(), [ref]$code)
            [void][double]::TryParse($parts[1].Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$seconds)
        }
        $ok = (-not $timedOut) -and ($code -ge 200 -and $code -lt 300)
        $result[$item.Id] = [pscustomobject]@{
            Ok          = $ok
            StatusCode  = $code
            TimeSeconds = $seconds
            Body        = $body
            TimedOut    = $timedOut
            Error       = if ($timedOut) { 'timeout' } elseif (-not $ok) { "http $code" } else { '' }
        }
    }
    return $result
}

function Get-ProxyGeoBatch {
    param([object[]]$Candidates, [int]$TimeoutSec = 4, $Policy = $null)
    $results = New-Object System.Collections.ArrayList
    $unique = @{}
    $list = New-Object System.Collections.ArrayList
    foreach ($c in @($Candidates)) {
        if (-not $c) { continue }
        if ($unique.ContainsKey($c.Key)) { continue }
        $unique[$c.Key] = $true
        [void]$list.Add($c)
    }
    if ($list.Count -eq 0) { return @() }
    $requests = @()
    foreach ($c in $list) { $requests += [pscustomobject]@{ Id = $c.Key; Proxy = $c.Url; Url = 'https://ipwho.is/' } }
    $response = Invoke-FailoverCurlBatch -Requests $requests -TimeoutSec $TimeoutSec
    $parsed = @{}
    $failed = New-Object System.Collections.ArrayList
    foreach ($c in $list) {
        $resp = $response[$c.Key]
        $geo = $null
        if ($resp) { $geo = ConvertFrom-FailoverGeoJson -Raw $resp.Body -Source 'ipwho' }
        if ($geo) {
            $parsed[$c.Key] = [pscustomobject]@{ Geo = $geo; LatencyMs = [int]([math]::Round($resp.TimeSeconds * 1000)); Error = '' }
        } else {
            [void]$failed.Add($c)
        }
    }
    if ($failed.Count -gt 0) {
        $fallbackRequests = @()
        foreach ($c in $failed) { $fallbackRequests += [pscustomobject]@{ Id = $c.Key; Proxy = $c.Url; Url = 'https://ipinfo.io/json' } }
        $fallback = Invoke-FailoverCurlBatch -Requests $fallbackRequests -TimeoutSec $TimeoutSec
        foreach ($c in $failed) {
            $resp = $fallback[$c.Key]
            $geo = $null
            if ($resp) { $geo = ConvertFrom-FailoverGeoJson -Raw $resp.Body -Source 'ipinfo' }
            if ($geo) {
                $parsed[$c.Key] = [pscustomobject]@{ Geo = $geo; LatencyMs = [int]([math]::Round($resp.TimeSeconds * 1000)); Error = '' }
            } else {
                $err = if ($resp -and $resp.Error) { [string]$resp.Error } else { 'unreachable' }
                $parsed[$c.Key] = [pscustomobject]@{ Geo = $null; LatencyMs = 0; Error = $err }
            }
        }
    }
    foreach ($c in $list) {
        $entry = $parsed[$c.Key]
        $geo = if ($entry) { $entry.Geo } else { $null }
        $reachable = [bool]($null -ne $geo)
        $regionMatch = $false
        if ($reachable -and $Policy) { $regionMatch = Test-FailoverRegionMatch -Geo $geo -Policy $Policy }
        [void]$results.Add([pscustomobject]@{
            Url         = $c.Url
            Host        = $c.Host
            Port        = $c.Port
            Key         = $c.Key
            Tool        = $c.Tool
            Source      = $c.Source
            ProcessName = $c.ProcessName
            SocksUrl    = $c.SocksUrl
            Reachable   = $reachable
            Geo         = $geo
            Ip          = if ($geo) { $geo.Ip } else { '' }
            Country     = if ($geo) { $geo.Country } else { '' }
            Region      = if ($geo) { $geo.Region } else { '' }
            City        = if ($geo) { $geo.City } else { '' }
            Timezone    = if ($geo) { $geo.Timezone } else { '' }
            Org         = if ($geo) { $geo.Org } else { '' }
            LatencyMs   = if ($entry) { [int]$entry.LatencyMs } else { 0 }
            RegionMatch = $regionMatch
            Error       = if ($entry) { [string]$entry.Error } else { 'unreachable' }
        })
    }
    return @($results)
}

function Select-FailoverCandidate {
    param([object[]]$Probed, $Settings, [string]$ActiveUrl = '')
    $reachable = @($Probed | Where-Object { $_.Reachable })
    if ($reachable.Count -eq 0) { return $null }
    $eligible = @($reachable | Where-Object { (-not $Settings.RequireRegionMatch) -or $_.RegionMatch })
    if ($eligible.Count -eq 0 -and $Settings.AllowRegionMismatch) { $eligible = $reachable }
    if ($eligible.Count -eq 0) { return $null }
    if ($ActiveUrl) {
        foreach ($cand in $eligible) {
            if ([string]$cand.Url -ieq $ActiveUrl) { return $cand }
        }
    }
    $preferred = @($Settings.PreferTools | ForEach-Object { [string]$_ })
    $scored = foreach ($cand in $eligible) {
        $rank = 999
        for ($i = 0; $i -lt $preferred.Count; $i++) {
            if ([string]$cand.Tool -ieq $preferred[$i]) { $rank = $i; break }
        }
        [pscustomobject]@{ Candidate = $cand; Rank = $rank; Latency = [double]$cand.LatencyMs }
    }
    $best = @($scored | Sort-Object Rank, Latency | Select-Object -First 1)
    if ($best.Count -gt 0) { return $best[0].Candidate }
    return $null
}

# ---------------------------------------------------------------------------
# Clash Verge 控制（命名管道 / TCP 控制器）
# ---------------------------------------------------------------------------

function ConvertFrom-ChunkedHttpBytes {
    param([byte[]]$Bytes)
    $ms = New-Object IO.MemoryStream
    $pos = 0
    while ($pos -lt $Bytes.Length) {
        $e = $pos
        while ($e -lt $Bytes.Length - 1 -and -not ($Bytes[$e] -eq 13 -and $Bytes[$e + 1] -eq 10)) { $e++ }
        if ($e -ge $Bytes.Length - 1) { break }
        $line = [Text.Encoding]::ASCII.GetString($Bytes, $pos, $e - $pos).Split(';')[0].Trim()
        $size = 0
        try { $size = [Convert]::ToInt32($line, 16) } catch { break }
        if ($size -le 0) { break }
        $pos = $e + 2
        if ($pos + $size -gt $Bytes.Length) { $size = $Bytes.Length - $pos }
        $ms.Write($Bytes, $pos, $size)
        $pos += $size + 2
    }
    return $ms.ToArray()
}

function Invoke-ClashPipeRequest {
    param([string]$PipeName, [string]$Method = 'GET', [string]$Path = '/proxies', [string]$Body = '', [string]$Secret = '')
    if (-not $PipeName) { throw '缺少管道名。' }
    $pipeName = $PipeName -replace '^\\\\\.\\pipe\\', ''
    $pipe = New-Object IO.Pipes.NamedPipeClientStream('.', $pipeName, [IO.Pipes.PipeDirection]::InOut)
    try {
        $pipe.Connect(2500)
        $pipe.ReadMode = [IO.Pipes.PipeTransmissionMode]::Byte
        $bodyBytes = if ($Body) { [Text.Encoding]::UTF8.GetBytes($Body) } else { [byte[]]@() }
        $header = "$Method $Path HTTP/1.1`r`nHost: localhost`r`nConnection: close`r`nContent-Type: application/json`r`nContent-Length: $($bodyBytes.Length)`r`n"
        if ($Secret) { $header += "Authorization: Bearer $Secret`r`n" }
        $header += "`r`n"
        $headerBytes = [Text.Encoding]::ASCII.GetBytes($header)
        $pipe.Write($headerBytes, 0, $headerBytes.Length)
        if ($bodyBytes.Length -gt 0) { $pipe.Write($bodyBytes, 0, $bodyBytes.Length) }
        $pipe.Flush()
        $ms = New-Object IO.MemoryStream
        $buffer = New-Object byte[] 16384
        while ($true) {
            $read = $pipe.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) { break }
            $ms.Write($buffer, 0, $read)
        }
        $raw = $ms.ToArray()
        $split = -1
        for ($i = 0; $i -le $raw.Length - 4; $i++) {
            if ($raw[$i] -eq 13 -and $raw[$i + 1] -eq 10 -and $raw[$i + 2] -eq 13 -and $raw[$i + 3] -eq 10) { $split = $i; break }
        }
        if ($split -lt 0) { throw '代理控制器响应格式异常。' }
        $headerText = [Text.Encoding]::ASCII.GetString($raw, 0, $split)
        $status = 0
        $m = [regex]::Match($headerText, '^HTTP/\d+\.\d+\s+(\d+)')
        if ($m.Success) { $status = [int]$m.Groups[1].Value }
        $bodyStart = $split + 4
        $bodyLen = $raw.Length - $bodyStart
        if ($bodyLen -le 0) { return [pscustomobject]@{ StatusCode = $status; Body = '' } }
        if ($headerText -match '(?im)^Transfer-Encoding:\s*chunked') {
            $bodyBytes = ConvertFrom-ChunkedHttpBytes -Bytes ($raw[$bodyStart..($raw.Length - 1)])
            $bodyText = [Text.Encoding]::UTF8.GetString($bodyBytes)
        } else {
            $bodyText = [Text.Encoding]::UTF8.GetString($raw, $bodyStart, $bodyLen)
        }
        return [pscustomobject]@{ StatusCode = $status; Body = $bodyText }
    } finally {
        $pipe.Dispose()
    }
}

function Invoke-ClashApi {
    param($Instance, [string]$Method = 'GET', [string]$Path = '/proxies', [string]$Body = '')
    $pipeError = $null
    if ($Instance -and $Instance.Pipe) {
        try {
            return Invoke-ClashPipeRequest -PipeName $Instance.Pipe -Method $Method -Path $Path -Body $Body -Secret $Instance.Secret
        } catch { $pipeError = $_ }
    }
    if ($Instance -and $Instance.Controller) {
        $url = 'http://' + $Instance.Controller + $Path
        $args = @('-sS', '--noproxy', '*', '--max-time', '4', '-X', $Method, '-H', 'Content-Type: application/json')
        if ($Instance.Secret) { $args += @('-H', "Authorization: Bearer $($Instance.Secret)") }
        if ($Body) { $args += @('--data-binary', $Body) }
        $args += @('-w', "`n%{http_code}", $url)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Curl
        $psi.Arguments = (@($args | ForEach-Object { ConvertTo-FailoverArg ([string]$_) }) -join ' ')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $process = [System.Diagnostics.Process]::Start($psi)
        $outTask = $process.StandardOutput.ReadToEndAsync()
        [void]$process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(5000)) { try { $process.Kill() } catch { } }
        $out = ''
        try { $out = [string]$outTask.GetAwaiter().GetResult() } catch { }
        try { $process.Dispose() } catch { }
        $text = $out.TrimEnd()
        $idx = $text.LastIndexOf("`n")
        $code = 0
        if ($idx -ge 0) {
            $bodyText = $text.Substring(0, $idx)
            [void][int]::TryParse($text.Substring($idx + 1).Trim(), [ref]$code)
            return [pscustomobject]@{ StatusCode = $code; Body = $bodyText }
        }
        return [pscustomobject]@{ StatusCode = 0; Body = '' }
    }
    if ($pipeError) { throw $pipeError }
    throw 'Clash 控制器不可用。'
}

function Get-ClashRescueCandidates {
    param($Proxies, [string]$GroupName, $Settings)
    $group = $Proxies.$GroupName
    $pattern = [string]$Settings.ClashRegionNodePattern
    $nodes = New-Object System.Collections.ArrayList
    foreach ($nodeName in @($group.all)) {
        $name = [string]$nodeName
        $nodeProp = $Proxies.PSObject.Properties[$name]
        if (-not $nodeProp) { continue }
        $type = [string]$nodeProp.Value.type
        if ($type -match 'Selector|URLTest|Fallback|LoadBalance|Relay') { continue }
        if ($pattern -and $name -notmatch $pattern) { continue }
        if ($nodeProp.Value.alive -eq $false) { continue }
        [void]$nodes.Add($name)
    }
    return @($nodes)
}

function Invoke-ClashRegionRescue {
    param($Discovery, $Probed, $Policy, $Settings, [int]$TimeoutSec = 4)
    if (-not $Discovery -or -not $Policy) { return $null }
    foreach ($inst in @($Discovery.ClashInstances)) {
        if (-not $inst.Port) { continue }
        if (-not $inst.Pipe -and -not $inst.Controller) { continue }
        $clashUrl = 'http://127.0.0.1:{0}' -f $inst.Port
        $probedMatch = @($Probed | Where-Object { $_.Url -ieq $clashUrl } | Select-Object -First 1)
        if ($probedMatch.Count -eq 0) {
            $extra = @(Get-ProxyGeoBatch -Candidates @((New-FailoverCandidate -Url $clashUrl -Tool $inst.Tool -Source 'clash-config')) -TimeoutSec $TimeoutSec -Policy $Policy)
            if ($extra.Count -eq 0 -or -not $extra[0].Reachable) { continue }
        } elseif (-not $probedMatch[0].Reachable) {
            continue
        }
        $response = $null
        try { $response = Invoke-ClashApi -Instance $inst -Method GET -Path '/proxies' } catch { continue }
        if (-not $response -or $response.StatusCode -ne 200 -or -not $response.Body) { continue }
        $data = $null
        try { $data = $response.Body | ConvertFrom-Json } catch { continue }
        $proxies = $data.proxies
        if (-not $proxies) { continue }

        $groupName = ''
        foreach ($candidateGroup in @('Proxy', 'PROXY', 'Select', 'GLOBAL')) {
            $prop = $proxies.PSObject.Properties[$candidateGroup]
            if ($prop -and $prop.Value.all -and @($prop.Value.all).Count -gt 0) {
                $nodesInGroup = @(Get-ClashRescueCandidates -Proxies $proxies -GroupName $candidateGroup -Settings $Settings)
                if ($nodesInGroup.Count -gt 0) { $groupName = $candidateGroup; break }
            }
        }
        if (-not $groupName) {
            foreach ($p in $proxies.PSObject.Properties) {
                if (-not $p.Value -or -not $p.Value.all) { continue }
                if ([string]$p.Value.type -notmatch 'Selector|URLTest|Fallback') { continue }
                $nodesInGroup = @(Get-ClashRescueCandidates -Proxies $proxies -GroupName $p.Name -Settings $Settings)
                if ($nodesInGroup.Count -gt 0) { $groupName = $p.Name; break }
            }
        }
        if (-not $groupName) { continue }

        $group = $proxies.$groupName
        $previous = [string]$group.now
        $nodes = @(Get-ClashRescueCandidates -Proxies $proxies -GroupName $groupName -Settings $Settings)
        if ($nodes.Count -eq 0) { continue }

        $tested = New-Object System.Collections.ArrayList
        foreach ($node in ($nodes | Select-Object -First 5)) {
            $delayPath = '/proxies/{0}/delay?timeout=2000&url=http://www.gstatic.com/generate_204' -f [Uri]::EscapeDataString($node)
            $delay = 0
            try {
                $delayResp = Invoke-ClashApi -Instance $inst -Method GET -Path $delayPath
                if ($delayResp -and $delayResp.StatusCode -eq 200 -and $delayResp.Body) {
                    $parsedDelay = $delayResp.Body | ConvertFrom-Json
                    if ($parsedDelay.delay -gt 0) { $delay = [int]$parsedDelay.delay }
                }
            } catch { }
            if ($delay -gt 0) {
                [void]$tested.Add([pscustomobject]@{ Node = $node; Delay = $delay })
                if ($tested.Count -ge 3) { break }
            }
        }
        if ($tested.Count -eq 0) {
            foreach ($node in ($nodes | Select-Object -First 3)) { [void]$tested.Add([pscustomobject]@{ Node = $node; Delay = 9999 }) }
        }
        $escapedGroup = [Uri]::EscapeDataString($groupName)
        foreach ($pick in @($tested | Sort-Object Delay)) {
            $body = ConvertTo-Json -Compress -InputObject ([ordered]@{ name = [string]$pick.Node })
            try {
                $put = Invoke-ClashApi -Instance $inst -Method PUT -Path ('/proxies/' + $escapedGroup) -Body $body
            } catch { continue }
            if (-not $put -or $put.StatusCode -notin @(200, 204)) { continue }
            Start-Sleep -Milliseconds 900
            $probeCand = New-FailoverCandidate -Url $clashUrl -Tool $inst.Tool -Source 'clash-config'
            $probe = @(Get-ProxyGeoBatch -Candidates @($probeCand) -TimeoutSec $TimeoutSec -Policy $Policy)
            if ($probe.Count -gt 0 -and $probe[0].Reachable -and $probe[0].RegionMatch) {
                return [pscustomobject]@{
                    Instance   = $inst
                    Candidate  = $probeCand
                    Probe      = $probe[0]
                    Group      = $groupName
                    Node       = [string]$pick.Node
                    Previous   = $previous
                    Delay      = [int]$pick.Delay
                    Port       = [int]$inst.Port
                }
            }
        }
        try {
            if ($previous) {
                $restoreBody = ConvertTo-Json -Compress -InputObject ([ordered]@{ name = $previous })
                [void](Invoke-ClashApi -Instance $inst -Method PUT -Path ('/proxies/' + $escapedGroup) -Body $restoreBody)
            }
        } catch { }
    }
    return $null
}

# ---------------------------------------------------------------------------
# 应用配置
# ---------------------------------------------------------------------------

function Test-ProxyFailoverSinksConsistent {
    param([string]$Url, $Config)
    if (-not $Url) { return $false }
    $expectedEnv = [string](Get-FailoverEnvProxyUrl -ActiveUrl $Url)
    foreach ($name in @($script:FailoverEnvNames)) {
        $value = [Environment]::GetEnvironmentVariable($name, 'User')
        if ([string]$value -ne $expectedEnv) { return $false }
    }
    $routing = Get-RoutingBackup
    if ($routing -and [bool]$routing.active) {
        $status = Get-RoutingStatus
        if (-not $status.Effective) { return $false }
        if ([string]$status.ConfiguredUrl -ne $Url) { return $false }
        return $true
    }
    $settings = Get-InternetSettings
    if ([int]$settings.ProxyEnable -ne 1) { return $false }
    $uri = [Uri]$Url
    $expected = '{0}:{1}' -f $uri.Host, $uri.Port
    if ([string]$settings.ProxyServer -notmatch [regex]::Escape($expected)) { return $false }
    return $true
}

function Apply-ProxyFailoverProxy {
    param($Candidate, $Config, $FailState, [string]$Reason, [bool]$UrlChanged = $false)
    [void](Ensure-ProxyFailoverBackup)
    $previousUrl = ''
    if ($Config -and $Config.proxy) { $previousUrl = [string]$Config.proxy.url }
    $Config.proxy.url = $Candidate.Url
    if ($Candidate.SocksUrl) { $Config.proxy.socksUrl = [string]$Candidate.SocksUrl }
    elseif ($Config.proxy.PSObject.Properties['socksUrl']) { $Config.proxy.socksUrl = '' }
    Save-Config $Config

    $envUrl = [string](Get-FailoverEnvProxyUrl -ActiveUrl ([string]$Candidate.Url))
    $envValues = @{}
    foreach ($name in @($script:FailoverEnvNames)) { $envValues[$name] = if ($envUrl) { $envUrl } else { $null } }
    Set-FailoverUserEnvironment -Values $envValues

    $routing = Get-RoutingBackup
    if ($routing -and [bool]$routing.active) {
        Enable-Routing
    } else {
        $settings = Get-InternetSettings
        $uri = [Uri]$Candidate.Url
        Set-ItemProperty -Path $settings.Path -Name ProxyEnable -Value 1 -Type DWord
        Set-ItemProperty -Path $settings.Path -Name ProxyServer -Value ('{0}:{1}' -f $uri.Host, $uri.Port)
        Update-ProxyNotifications
    }

    $needGithub = $UrlChanged -or [bool]$FailState.githubWasOptimized
    if ($needGithub) {
        $githubBackup = $null
        try { $githubBackup = Get-GithubBackup } catch { }
        $canOptimize = [bool](Get-Command Invoke-GithubOptimize -ErrorAction SilentlyContinue)
        if ($canOptimize -and ($FailState.githubWasOptimized -or ($githubBackup -and [bool]$githubBackup.active))) {
            try {
                [void](Invoke-GithubOptimize)
                $FailState.githubWasOptimized = $false
            } catch {
                Write-Log 'proxy-failover-warn' @{ message = ('GitHub 代理同步失败：' + $_.Exception.Message) }
            }
        }
    }
}

function Set-ProxyFailoverDirect {
    param($Config, $FailState, [string]$Reason)
    [void](Ensure-ProxyFailoverBackup)
    $githubBackup = $null
    try { $githubBackup = Get-GithubBackup } catch { }
    if ($githubBackup -and [bool]$githubBackup.active) {
        $FailState.githubWasOptimized = $true
        $canRestore = [bool](Get-Command Invoke-GithubRestore -ErrorAction SilentlyContinue)
        if ($canRestore) {
            try { [void](Invoke-GithubRestore) } catch { }
        }
    }
    if (Get-Command git -ErrorAction SilentlyContinue) {
        $previousPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            foreach ($key in @('http.proxy', 'https.proxy')) {
                $gitValue = & git config --global --get $key 2>$null
                if ($LASTEXITCODE -eq 0 -and $gitValue -and ([string]$gitValue -match '^https?://(127\.0\.0\.1|localhost|\[::1\])(:\d+)?/?$')) {
                    & git config --global --unset-all $key 2>$null | Out-Null
                }
            }
        } finally {
            $ErrorActionPreference = $previousPreference
        }
    }
    $directEnvUrl = [string](Get-FailoverEnvProxyUrl -ActiveUrl '')
    $clearValues = @{}
    foreach ($name in @($script:FailoverEnvNames)) { $clearValues[$name] = if ($directEnvUrl) { $directEnvUrl } else { $null } }
    Set-FailoverUserEnvironment -Values $clearValues
    $settings = Get-InternetSettings
    Set-ItemProperty -Path $settings.Path -Name ProxyEnable -Value 0 -Type DWord
    if ($settings.AutoConfigUrl) {
        Remove-ItemProperty -Path $settings.Path -Name AutoConfigURL -ErrorAction SilentlyContinue
    }
    Update-ProxyNotifications
}

function Restore-ProxyFailoverSettings {
    $backup = Read-FailoverJsonFile -Path (Get-ProxyFailoverBackupPath)
    if (-not $backup) { throw '没有找到代理容错的原始备份。' }
    if ($backup.env) {
        $restoreValues = @{}
        foreach ($prop in $backup.env.PSObject.Properties) {
            $value = $prop.Value
            if ($null -eq $value -or [string]$value -eq '') { $value = $null }
            $restoreValues[$prop.Name] = $value
        }
        Set-FailoverUserEnvironment -Values $restoreValues
    }
    if ($backup.system) {
        $settings = Get-InternetSettings
        Set-ItemProperty -Path $settings.Path -Name ProxyEnable -Value ([int]$backup.system.ProxyEnable) -Type DWord
        Set-ItemProperty -Path $settings.Path -Name ProxyServer -Value ([string]$backup.system.ProxyServer)
        Set-ItemProperty -Path $settings.Path -Name ProxyOverride -Value ([string]$backup.system.ProxyOverride)
        if ($backup.system.AutoConfigUrl) { Set-ItemProperty -Path $settings.Path -Name AutoConfigURL -Value ([string]$backup.system.AutoConfigUrl) }
        else { Remove-ItemProperty -Path $settings.Path -Name AutoConfigURL -ErrorAction SilentlyContinue }
        Update-ProxyNotifications
    }
    if ($backup.configUrl) {
        $config = Get-Config
        $config.proxy.url = [string]$backup.configUrl
        Save-Config $config
    }
    $state = Get-ProxyFailoverState
    $state.mode = 'restored'
    $state.failOpen = $false
    $state.activeUrl = ''
    $state.reason = 'restore'
    $state.updatedAt = (Get-Date).ToString('o')
    Save-ProxyFailoverState $state
    Write-Log 'proxy-failover-restore' @{ restored = $true; proxy = [string]$backup.configUrl }
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------

function ConvertTo-FailoverCandidateSummary {
    param([object[]]$Probed)
    $items = New-Object System.Collections.ArrayList
    foreach ($p in @($Probed)) {
        [void]$items.Add([ordered]@{
            url         = [string]$p.Url
            tool        = [string]$p.Tool
            source      = [string]$p.Source
            reachable   = [bool]$p.Reachable
            country     = [string]$p.Country
            region      = [string]$p.Region
            city        = [string]$p.City
            latencyMs   = [int]$p.LatencyMs
            regionMatch = [bool]$p.RegionMatch
            error       = [string]$p.Error
        })
    }
    return @($items)
}

function Invoke-ProxyFailover {
    param([switch]$Force, [switch]$Quiet, [string]$Reason = 'manual')
    $settings = Get-FailoverSettings
    $failState = Get-ProxyFailoverState
    if (-not $settings.Enabled) { return $failState }
    if (Get-Command Ensure-FailoverRelay -ErrorAction SilentlyContinue) {
        try { [void](Ensure-FailoverRelay -WaitMs 4000) } catch { Write-Log 'proxy-failover-warn' @{ message = ('本地容错转发启动失败：' + $_.Exception.Message) } }
    }
    $now = Get-Date
    if (-not $Force -and $failState.lastProbeAt) {
        try {
            $age = ($now - [datetime]::Parse([string]$failState.lastProbeAt)).TotalSeconds
            if ($age -ge 0 -and $age -lt [double]$settings.ThrottleSeconds) { return $failState }
        } catch { }
    }
    $config = Get-Config
    $script:Config = $config
    $policy = Get-FailoverRegionPolicy -Config $config
    $discovery = Get-LocalProxyCandidates -Settings $settings -Config $config -FailState $failState
    $candidates = @($discovery.Candidates)
    $probed = @()
    if ($candidates.Count -gt 0) {
        $probed = @(Get-ProxyGeoBatch -Candidates $candidates -TimeoutSec ([int]$settings.ProbeTimeoutSec) -Policy $policy)
    }
    $activeBefore = ''
    if ($failState.mode -eq 'proxy') { $activeBefore = [string]$failState.activeUrl }
    $selected = Select-FailoverCandidate -Probed $probed -Settings $settings -ActiveUrl $activeBefore

    $clashInfo = $null
    if (-not $selected -and $settings.RequireRegionMatch -and $settings.ClashAutoSelect) {
        $rescue = Invoke-ClashRegionRescue -Discovery $discovery -Probed $probed -Policy $policy -Settings $settings -TimeoutSec ([int]$settings.ProbeTimeoutSec)
        if ($rescue) {
            $probe = $rescue.Probe
            $existing = @($probed | Where-Object { $_.Url -ieq $probe.Url } | Select-Object -First 1)
            if ($existing.Count -gt 0) {
                $existing[0].Reachable = $true
                $existing[0].Geo = $probe.Geo
                $existing[0].Ip = $probe.Ip
                $existing[0].Country = $probe.Country
                $existing[0].Region = $probe.Region
                $existing[0].City = $probe.City
                $existing[0].Timezone = $probe.Timezone
                $existing[0].Org = $probe.Org
                $existing[0].LatencyMs = $probe.LatencyMs
                $existing[0].RegionMatch = $probe.RegionMatch
                $existing[0].Error = ''
                $existing[0].Tool = $rescue.Instance.Tool
                if (-not $existing[0].SocksUrl) { $existing[0].SocksUrl = 'socks5://127.0.0.1:{0}' -f $rescue.Port }
            } else {
                $probe.Tool = $rescue.Instance.Tool
                $probe.Source = 'clash-config'
                $probe.SocksUrl = 'socks5://127.0.0.1:{0}' -f $rescue.Port
                $probed += $probe
            }
            $clashInfo = [ordered]@{
                tool       = [string]$rescue.Instance.Tool
                port       = [int]$rescue.Port
                group      = [string]$rescue.Group
                node       = [string]$rescue.Node
                previous   = [string]$rescue.Previous
                delay      = [int]$rescue.Delay
                switchedAt = $now.ToString('o')
            }
            $selected = Select-FailoverCandidate -Probed $probed -Settings $settings -ActiveUrl ''
        }
    }

    if (-not $selected) {
        $unknown = @(Get-UnknownLoopbackCandidates -Discovery $discovery -Settings $settings)
        if ($unknown.Count -gt 0) {
            $extraProbed = @(Get-ProxyGeoBatch -Candidates $unknown -TimeoutSec ([int]$settings.ProbeTimeoutSec) -Policy $policy)
            if ($extraProbed.Count -gt 0) {
                $probed += $extraProbed
                $selected = Select-FailoverCandidate -Probed $probed -Settings $settings -ActiveUrl ''
                $discovered = @($failState.discoveredEndpoints)
                foreach ($item in @($extraProbed | Where-Object { $_.Reachable })) {
                    $exists = @($discovered | Where-Object { $_.url -ieq $item.Url })
                    if ($exists.Count -eq 0) {
                        $discovered += [pscustomobject]@{ url = $item.Url; tool = $item.Tool }
                    }
                }
                if ($discovered.Count -gt 10) { $discovered = @($discovered | Select-Object -Last 10) }
                $failState.discoveredEndpoints = @($discovered)
            }
        }
    }

    $failState.lastProbeAt = $now.ToString('o')
    $failState.candidates = @(ConvertTo-FailoverCandidateSummary -Probed $probed)
    if ($clashInfo) { $failState.clash = [pscustomobject]$clashInfo }

    if ($selected) {
        $targetUrl = [string]$selected.Url
        $wasDirect = ($failState.mode -eq 'direct') -or [bool]$failState.failOpen
        $previousActiveUrl = [string]$failState.activeUrl
        $urlChanged = ($failState.mode -ne 'proxy') -or ($previousActiveUrl -ine $targetUrl)
        $sinksOk = Test-ProxyFailoverSinksConsistent -Url $targetUrl -Config $config
        if ($urlChanged -or -not $sinksOk) {
            Apply-ProxyFailoverProxy -Candidate $selected -Config $config -FailState $failState -Reason $Reason -UrlChanged $urlChanged
        }
        $failState.mode = 'proxy'
        $failState.failOpen = $false
        $failState.activeUrl = $targetUrl
        $failState.activeTool = [string]$selected.Tool
        $failState.activeCountry = [string]$selected.Country
        $failState.activeRegion = [string]$selected.Region
        $failState.activeIp = [string]$selected.Ip
        $failState.lastKnownUrl = $targetUrl
        if ($urlChanged) {
            $failState.lastSwitchAt = $now.ToString('o')
            $failState.lastSwitchFrom = $previousActiveUrl
            $failState.reason = $Reason
            if ($wasDirect) {
                Write-Log 'proxy-failover-recover' @{ proxy = $targetUrl; tool = [string]$selected.Tool; country = [string]$selected.Country; region = [string]$selected.Region; reason = $Reason }
            } else {
                Write-Log 'proxy-failover-switch' @{ 'from' = $previousActiveUrl; to = $targetUrl; tool = [string]$selected.Tool; country = [string]$selected.Country; region = [string]$selected.Region; reason = $Reason }
            }
        } elseif (-not $sinksOk) {
            Write-Log 'proxy-failover-repair' @{ proxy = $targetUrl; tool = [string]$selected.Tool; reason = $Reason }
        }
    } else {
        $wasDirect = ($failState.mode -eq 'direct') -and [bool]$failState.failOpen
        $directEnvExpected = [string](Get-FailoverEnvProxyUrl -ActiveUrl '')
        $directSinksOk = $true
        foreach ($name in @($script:FailoverEnvNames)) {
            if ([string][Environment]::GetEnvironmentVariable($name, 'User') -ne $directEnvExpected) { $directSinksOk = $false }
        }
        $directSystem = Get-InternetSettings
        if ([int]$directSystem.ProxyEnable -eq 1 -or [string]$directSystem.AutoConfigUrl) { $directSinksOk = $false }
        if (-not $wasDirect -or -not $directSinksOk) {
            $previousActiveUrl = [string]$failState.activeUrl
            Set-ProxyFailoverDirect -Config $config -FailState $failState -Reason $Reason
            $failState.lastSwitchAt = $now.ToString('o')
            $failState.lastSwitchFrom = $previousActiveUrl
            $failState.reason = $Reason
            Write-Log 'proxy-failover-direct' @{ 'from' = $previousActiveUrl; mode = 'direct'; count = @($probed).Count; reason = $Reason; env = $directEnvExpected; repair = [bool]($wasDirect -and -not $directSinksOk) }
        }
        if ($failState.activeUrl) { $failState.lastKnownUrl = [string]$failState.activeUrl }
        $failState.mode = 'direct'
        $failState.failOpen = $true
        $failState.activeUrl = ''
        $failState.activeTool = '直连兜底'
        $failState.activeCountry = ''
        $failState.activeRegion = ''
        $failState.activeIp = ''
    }
    $failState.updatedAt = $now.ToString('o')
    Save-ProxyFailoverState $failState
    if (-not $Quiet) {
        if ($failState.mode -eq 'proxy') {
            Write-Host ("代理容错：{0} ({1} · {2} {3} · {4} ms) -> {5}" -f $failState.activeTool, $failState.activeCountry, $failState.activeRegion, $failState.activeIp, $(if ($selected) { $selected.LatencyMs } else { 0 }), $failState.activeUrl) -ForegroundColor Green
        } else {
            Write-Host '代理容错：所有本机代理均不可用，已切换直连兜底（已关闭系统代理；代理环境变量走本机固定端口容错转发或已清空；Kimi Code 与国内服务可继续直连使用）。' -ForegroundColor Yellow
        }
        foreach ($p in @($probed)) {
            $stateText = if ($p.Reachable) { if ($p.RegionMatch) { '可用·地区匹配' } else { '可用·地区不符' } } else { '不可用' }
            Write-Host ("  - {0} [{1}] {2} {3} {4} ({5})" -f $p.Tool, $p.Url, $stateText, $p.Country, $p.Region, $p.Error) -ForegroundColor DarkGray
        }
    }
    return $failState
}

# ---------------------------------------------------------------------------
# 自动巡检计划任务
# ---------------------------------------------------------------------------

function Get-ProxyFailoverTaskName { return 'AI-Desktop-Guard-ProxyFailover' }

function Invoke-ProxyWatchInstall {
    param([int]$IntervalMinutes = 0)
    $settings = Get-FailoverSettings
    if ($IntervalMinutes -le 0) { $IntervalMinutes = [int]$settings.WatchIntervalMinutes }
    if ($IntervalMinutes -lt 1) { $IntervalMinutes = 2 }
    $relayVbs = Join-Path $ScriptRoot 'bin\start-relay.vbs'
    $ensureVbs = Join-Path $ScriptRoot 'bin\start-proxy-ensure.vbs'
    if (-not (Test-Path $relayVbs)) { throw "缺少本地容错转发启动脚本：$relayVbs" }
    if (-not (Test-Path $ensureVbs)) { throw "缺少代理容错启动脚本：$ensureVbs" }
    $taskName = Get-ProxyFailoverTaskName
    $action = 'wscript.exe "{0}"' -f $ensureVbs
    $output = & schtasks.exe /Create /TN $taskName /TR $action /SC MINUTE /MO $IntervalMinutes /F 2>&1
    if ($LASTEXITCODE -ne 0) { throw ("创建自动巡检任务失败：{0}" -f ($output -join ' ')) }
    $runPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    Set-ItemProperty -Path $runPath -Name 'AI-Desktop-Guard-Relay' -Value ('wscript.exe "' + $relayVbs + '"') -Type String
    Set-ItemProperty -Path $runPath -Name 'AI-Desktop-Guard-ProxyStartup' -Value ('wscript.exe "' + $ensureVbs + '"') -Type String
    $relayStarted = Ensure-FailoverRelay -WaitMs 4000
    Write-Log 'proxy-watch-install' @{ count = $IntervalMinutes; mode = 'schtasks'; relay = [bool]$relayStarted; startup = 'run-key' }
    Write-Host ("已安装自动巡检任务 {0}，每 {1} 分钟检查一次本机代理并自动切换/直连兜底。" -f $taskName, $IntervalMinutes) -ForegroundColor Green
    Write-Host '已安装登录自启：AI-Desktop-Guard-Relay（固定端口容错转发）与 AI-Desktop-Guard-ProxyStartup（登录后立即执行代理容错）。' -ForegroundColor Green
    return 0
}

function Invoke-ProxyWatchRemove {
    $taskName = Get-ProxyFailoverTaskName
    $output = & schtasks.exe /Delete /TN $taskName /F 2>&1
    if ($LASTEXITCODE -ne 0) {
        $text = ($output -join ' ')
        if ($text -match 'cannot find|找不到|ERROR: The system cannot find') {
            Write-Host ("自动巡检任务 {0} 不存在，继续清理登录自启。" -f $taskName) -ForegroundColor Yellow
        } else {
            throw ("删除自动巡检任务失败：{0}" -f $text)
        }
    }
    $runPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    Remove-ItemProperty -Path $runPath -Name 'AI-Desktop-Guard-Relay' -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $runPath -Name 'AI-Desktop-Guard-ProxyStartup' -ErrorAction SilentlyContinue
    $failState = Get-ProxyFailoverState
    $fallbackUrl = ''
    if ($failState -and $failState.mode -eq 'proxy') { $fallbackUrl = [string]$failState.activeUrl }
    $envValues = @{}
    foreach ($name in @($script:FailoverEnvNames)) { $envValues[$name] = if ($fallbackUrl) { $fallbackUrl } else { $null } }
    Set-FailoverUserEnvironment -Values $envValues
    if (Get-Command Stop-FailoverRelayProcess -ErrorAction SilentlyContinue) { Stop-FailoverRelayProcess }
    Write-Log 'proxy-watch-remove' @{ task = $taskName; relay = $false; startup = $false }
    Write-Host ("已移除自动巡检任务 {0}、登录自启与本地容错转发。" -f $taskName) -ForegroundColor Green
    return 0
}

function Invoke-ProxyEnsureAction {
    param([switch]$Quiet)
    $mutex = New-Object System.Threading.Mutex($false, 'Local\AI-Desktop-Guard-ProxyEnsure')
    $acquired = $false
    try { $acquired = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }
    if (-not $acquired) {
        try { $mutex.Dispose() } catch { }
        return 0
    }
    try {
        $state = Invoke-ProxyFailover -Force -Quiet:$Quiet -Reason 'cli'
    } finally {
        try { $mutex.ReleaseMutex() } catch { }
        try { $mutex.Dispose() } catch { }
    }
    return 0
}

function Invoke-ProxyStatusAction {
    $status = Get-ProxyFailoverStatus
    Write-Host ''
    Write-Host '== 代理容错状态 ==' -ForegroundColor Cyan
    Write-Host ("  模式：{0}" -f $(if ($status.Mode -eq 'proxy') { '代理模式' } elseif ($status.FailOpen) { '直连兜底' } else { $status.Mode })) -ForegroundColor White
    Write-Host ("  当前出口：{0}  {1}" -f $status.ActiveTool, $status.ActiveUrl) -ForegroundColor Gray
    if ($status.ActiveCountry) { Write-Host ("  出口地区：{0}, {1}" -f $status.ActiveRegion, $status.ActiveCountry) -ForegroundColor Gray }
    Write-Host ("  上次探测：{0}    上次切换：{1}" -f $status.LastProbeAt, $status.LastSwitchAt) -ForegroundColor DarkGray
    if (Get-Command Get-FailoverRelayStatus -ErrorAction SilentlyContinue) {
        $relay = Get-FailoverRelayStatus
        Write-Host ("  本地容错转发：{0} {1}" -f $relay.url, $(if ($relay.alive) { '运行中' } else { '未运行' })) -ForegroundColor $(if ($relay.alive) { 'Green' } else { 'Yellow' })
        if ($relay.alive) {
            Write-Host ("    总连接 {0} · 走上游 {1} · 直连 {2} · 上游失效回落 {3}" -f $relay.totalConnections, $relay.upstreamConnections, $relay.directConnections, $relay.directFallbacks) -ForegroundColor DarkGray
        }
    }
    if ($status.AttemptedUrl) { Write-Host ("  配置中的代理：{0}" -f $status.AttemptedUrl) -ForegroundColor DarkGray }
    if (@($status.Candidates).Count -gt 0) {
        Write-Host '  候选探测：' -ForegroundColor DarkGray
        foreach ($c in @($status.Candidates)) {
            $text = if ($c.reachable) { if ($c.regionMatch) { '可用·地区匹配' } else { '可用·地区不符' } } else { '不可用' }
            Write-Host ("    - {0} [{1}] {2} {3} {4} ({5} ms)" -f $c.tool, $c.url, $text, $c.country, $c.region, $c.latencyMs) -ForegroundColor DarkGray
        }
    }
    if ($status.Clash) { Write-Host ("  Clash 节点：{0} / {1}" -f $status.Clash.group, $status.Clash.node) -ForegroundColor DarkGray }
    return 0
}
