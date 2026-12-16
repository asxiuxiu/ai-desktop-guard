#requires -Version 5.1
# 断线自动切断守护：监控 Claude / Codex 桌面端实际使用的代理，
# 代理断开时立即结束对应应用进程，防止应用回落直连暴露本地环境。

function Get-ConnectionGuardStatePath {
    if (-not $StateDir) { throw 'StateDir 未初始化。' }
    return (Join-Path $StateDir 'connection-guard.json')
}

function Get-ConnectionGuardSettings {
    $defaults = [ordered]@{
        Enabled                  = $true
        LoopDelayMs              = 400
        ProcessPollMs            = 600
        TcpTimeoutMs             = 400
        TcpFailureThreshold      = 3
        ProbeIntervalMs          = 2500
        ProbeTimeoutMs           = 9000
        ProbeConnectTimeoutMs    = 6000
        ProbeUrl                 = 'https://www.gstatic.com/generate_204'
        ProbeFailureThreshold    = 3
        TriggerFailover          = $true
        FailoverCooldownSec      = 15
    }
    $source = $null
    if ($script:Config -and $script:Config.PSObject.Properties['connectionGuard']) { $source = $script:Config.connectionGuard }
    if ($source) {
        foreach ($key in @($defaults.Keys)) {
            $prop = $source.PSObject.Properties[$key]
            if ($prop -and $null -ne $prop.Value) {
                if ($prop.Value -is [bool]) { $defaults[$key] = [bool]$prop.Value }
                elseif ($prop.Value -is [int] -or $prop.Value -is [long] -or $prop.Value -is [double]) { $defaults[$key] = $prop.Value }
                else { $defaults[$key] = [string]$prop.Value }
            }
        }
    }
    return [pscustomobject]$defaults
}

function Get-ProxyServerFromCommandLine {
    param([string]$CommandLine)
    if (-not $CommandLine) { return '' }
    $m = [regex]::Match($CommandLine, '--proxy-server=(?:"([^"]+)"|''([^'']+)''|([^\s"]+))')
    if (-not $m.Success) { return '' }
    foreach ($index in @(1, 2, 3)) {
        if ($m.Groups[$index].Success -and $m.Groups[$index].Value) { return $m.Groups[$index].Value.Trim() }
    }
    return ''
}

function Resolve-ProtectedAppProxy {
    param(
        [string]$StateMode = '',
        [string]$ActiveUrl = '',
        [string[]]$CommandLines = @()
    )
    if ($StateMode -eq 'direct' -or $StateMode -eq 'fail-open' -or $StateMode -eq 'restored') {
        return [pscustomobject]@{ Protected = $false; ProxyUrl = ''; Reason = 'direct-mode' }
    }
    foreach ($line in @($CommandLines)) {
        $explicit = Get-ProxyServerFromCommandLine -CommandLine ([string]$line)
        if ($explicit) {
            $info = Test-LoopbackProxyUrl $explicit
            if ($info) { return [pscustomobject]@{ Protected = $true; ProxyUrl = $info.Url; Reason = 'explicit' } }
            return [pscustomobject]@{ Protected = $true; ProxyUrl = $explicit; Reason = 'explicit-remote' }
        }
    }
    $active = Test-LoopbackProxyUrl $ActiveUrl
    if ($active) { return [pscustomobject]@{ Protected = $true; ProxyUrl = $active.Url; Reason = 'system' } }
    return [pscustomobject]@{ Protected = $false; ProxyUrl = ''; Reason = 'no-active-proxy' }
}

function Test-ProxyTcpFast {
    param([string]$Url, [int]$TimeoutMs = 400)
    $client = $null
    try {
        $uri = [Uri]$Url
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect($uri.Host, $uri.Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $client.EndConnect($ar)
        return $true
    } catch {
        return $false
    } finally {
        if ($client) { try { $client.Close() } catch { } }
    }
}

function Test-ProxyHttpProbe {
    param(
        [string]$ProxyUrl,
        [string]$ProbeUrl = 'https://www.gstatic.com/generate_204',
        [int]$TimeoutMs = 9000,
        [int]$ConnectTimeoutMs = 6000
    )
    if (-not $ProxyUrl -or -not (Test-Path $Curl)) { return $false }
    $connectSec = [math]::Max(2, [int][math]::Ceiling($ConnectTimeoutMs / 1000.0))
    $timeoutSec = [math]::Max($connectSec + 1, [int][math]::Ceiling($TimeoutMs / 1000.0))
    $curlArgs = @('-sS', '--ssl-no-revoke', '--connect-timeout', "$connectSec", '--max-time', "$timeoutSec", '--proxy', $ProxyUrl, '-o', 'NUL', '-w', '%{http_code}', $ProbeUrl)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Curl
    $psi.Arguments = (@($curlArgs | ForEach-Object { if ([string]$_ -match '\s' -or [string]$_ -eq '') { '""' } else { [string]$_ } }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::ASCII
    try {
        $process = [System.Diagnostics.Process]::Start($psi)
        $outTask = $process.StandardOutput.ReadToEndAsync()
        [void]$process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutMs + 1500)) {
            try { $process.Kill() } catch { }
            return $false
        }
        $code = 0
        try { $code = [int]$process.ExitCode } catch { }
        $text = ''
        try { $text = ([string]$outTask.GetAwaiter().GetResult()).Trim() } catch { }
        try { $process.Dispose() } catch { }
        if ($code -ne 0) { return $false }
        if ($text -match '^2\d\d$' -or $text -eq '204') { return $true }
        return $false
    } catch {
        return $false
    }
}

function Get-ProtectedAppGroups {
    param([hashtable]$CommandLineCache = @{})
    $groups = @{ claude = @(); codex = @() }
    $procs = @(Get-Process -Name 'Claude', 'ChatGPT', 'codex' -ErrorAction SilentlyContinue)
    foreach ($p in $procs) {
        $path = ''
        try { $path = [string]$p.Path } catch { continue }
        if (-not $path) { continue }
        $key = ''
        if ($path -like '*\WindowsApps\Claude_*\app\Claude.exe') { $key = 'claude' }
        elseif ($path -like '*\WindowsApps\OpenAI.Codex_*\app\ChatGPT.exe') { $key = 'codex' }
        elseif ($path -like '*\WindowsApps\OpenAI.Codex_*\app\resources\codex.exe') { $key = 'codex' }
        elseif ($path -like '*\AppData\Local\OpenAI\Codex\bin\*\codex.exe') { $key = 'codex' }
        if (-not $key) { continue }
        $procId = [int]$p.Id
        if (-not $CommandLineCache.ContainsKey($procId)) {
            $cmdLine = ''
            try {
                $info = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $procId) -ErrorAction SilentlyContinue
                if ($info -and $info.CommandLine) { $cmdLine = [string]$info.CommandLine }
            } catch { }
            $CommandLineCache[$procId] = $cmdLine
        }
        $groups[$key] += [pscustomobject]@{
            Id          = $procId
            Path        = $path
            CommandLine = [string]$CommandLineCache[$procId]
        }
    }
    return $groups
}

function Stop-ProtectedAppProcesses {
    param([string]$AppKey, [object[]]$Processes)
    $killed = 0
    $seen = @{}
    foreach ($proc in @($Processes)) {
        if (-not $proc) { continue }
        $procId = [int]$proc.Id
        if ($seen.ContainsKey($procId)) { continue }
        $seen[$procId] = $true
        try {
            if (Get-Process -Id $procId -ErrorAction SilentlyContinue) {
                Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
                $killed++
            }
        } catch { }
    }
    if ($AppKey -eq 'codex') {
        $backends = @(Get-Process -Name 'codex' -ErrorAction SilentlyContinue | Where-Object {
            try {
                $path = [string]$_.Path
                ($path -like '*\WindowsApps\OpenAI.Codex_*\app\resources\codex.exe') -or ($path -like '*\AppData\Local\OpenAI\Codex\bin\*\codex.exe')
            } catch { $false }
        })
        foreach ($backend in $backends) {
            try {
                if (Get-Process -Id $backend.Id -ErrorAction SilentlyContinue) {
                    Stop-Process -Id $backend.Id -Force -ErrorAction SilentlyContinue
                    $killed++
                }
            } catch { }
        }
    }
    return $killed
}

function Start-ConnectionGuardFailover {
    $launcher = Join-Path $ScriptRoot 'launcher.ps1'
    $argLine = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $launcher + '" -Action proxy-ensure -NonInteractive'
    try {
        return (Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -WindowStyle Hidden -PassThru)
    } catch {
        return $null
    }
}

function Request-ConnectionGuardFailover {
    param([hashtable]$Runtime, [string]$Reason, [int]$CooldownSec = 15)
    if ($Runtime.Proc) {
        try {
            if (-not $Runtime.Proc.HasExited) { return }
        } catch { }
        $Runtime.Proc = $null
    }
    $now = Get-Date
    if ($Runtime.LastAt -and (($now - $Runtime.LastAt).TotalSeconds -lt $CooldownSec)) { return }
    $proc = Start-ConnectionGuardFailover
    if ($proc) {
        $Runtime.Proc = $proc
        $Runtime.LastAt = $now
        Write-Log 'kill-switch-failover' @{ pid = $proc.Id; reason = $Reason }
    }
}

function Invoke-ConnectionGuard {
    param([switch]$Once)
    if (-not $Once) {
        $existing = Read-FailoverJsonFile -Path (Get-ConnectionGuardStatePath)
        if ($existing -and $existing.pid -and ([int]$existing.pid -ne [int]$PID)) {
            $existingProc = $null
            try { $existingProc = Get-CimInstance Win32_Process -Filter ("ProcessId=" + [int]$existing.pid) -ErrorAction SilentlyContinue } catch { }
            if ($existingProc -and ([string]$existingProc.CommandLine -match 'launcher\.ps1.*-Action\s+watchdog')) {
                Write-Host ("断线守护已在运行（PID {0}）。" -f $existing.pid)
                return 0
            }
        }
    }
    $settings = Get-ConnectionGuardSettings
    if (-not $settings.Enabled -and -not $Once) {
        Write-Host '断线自动切断在配置中已关闭。'
        return 0
    }
    $pidPath = Get-ConnectionGuardStatePath
    $selfPid = [int]$PID
    $startedAt = (Get-Date).ToString('o')
    $kills = 0
    $lastKillAt = ''
    $lastKillApps = @()
    $lastKillReason = ''
    $lastKillProxy = ''
    $procCache = @{}
    $health = @{}
    $groups = @{ claude = @(); codex = @() }
    $lastProcessPoll = [datetime]::MinValue
    $lastStateWrite = [datetime]::MinValue
    $runtime = @{ Proc = $null; LastAt = [datetime]::MinValue }
    $lastRelayCheck = [datetime]::MinValue
    if (-not $Once) { Write-Log 'kill-switch-start' @{ pid = $selfPid } }
    if (-not $Once) {
        try {
            if (Get-Command Ensure-FailoverRelay -ErrorAction SilentlyContinue) { [void](Ensure-FailoverRelay -WaitMs 3500) }
        } catch { }
        try {
            $startupFailover = Start-ConnectionGuardFailover
            if ($startupFailover) { Write-Log 'kill-switch-startup-failover' @{ pid = $startupFailover.Id } }
        } catch { }
    }
    try {
        while ($true) {
            $now = Get-Date
            if (($now - $lastRelayCheck).TotalSeconds -ge 30) {
                $lastRelayCheck = $now
                try {
                    if ((Get-Command Test-FailoverRelayAlive -ErrorAction SilentlyContinue) -and (Get-Command Ensure-FailoverRelay -ErrorAction SilentlyContinue)) {
                        if (-not (Test-FailoverRelayAlive -TimeoutMs 250)) { [void](Ensure-FailoverRelay -WaitMs 3000) }
                    }
                } catch { }
            }
            $settings = Get-ConnectionGuardSettings
            $config = Get-Config
            $failState = Get-ProxyFailoverState
            $globalMode = [string]$failState.mode
            $globalActive = ''
            if ($globalMode -eq 'proxy') { $globalActive = [string]$failState.activeUrl }
            elseif ($globalMode -eq 'direct' -or $globalMode -eq 'restored') { $globalActive = '' }
            else { $globalActive = [string]$config.proxy.url }
            if (($now - $lastProcessPoll).TotalMilliseconds -ge [double]$settings.ProcessPollMs) {
                $lastProcessPoll = $now
                $groups = Get-ProtectedAppGroups -CommandLineCache $procCache
                $aliveIds = @{}
                foreach ($key in @('claude', 'codex')) {
                    foreach ($proc in @($groups[$key])) { $aliveIds[[int]$proc.Id] = $true }
                }
                foreach ($cacheId in @($procCache.Keys)) {
                    if (-not $aliveIds.ContainsKey([int]$cacheId)) { [void]$procCache.Remove($cacheId) }
                }
            }
            $anyApps = (@($groups.claude).Count + @($groups.codex).Count) -gt 0
            if ($anyApps) {
                foreach ($key in @('claude', 'codex')) {
                    $procs = @($groups[$key])
                    if ($procs.Count -eq 0) { continue }
                    $cmdLines = @($procs | ForEach-Object { [string]$_.CommandLine })
                    $decision = Resolve-ProtectedAppProxy -StateMode $globalMode -ActiveUrl $globalActive -CommandLines $cmdLines
                    if (-not $decision.Protected) {
                        $killed = Stop-ProtectedAppProcesses -AppKey $key -Processes $procs
                        $kills++
                        $lastKillAt = $now.ToString('o')
                        $lastKillApps = @($key)
                        $lastKillReason = [string]$decision.Reason
                        $lastKillProxy = ''
                        Write-Log 'kill-switch-kill' @{ app = $key; reason = [string]$decision.Reason; count = $killed }
                        $groups[$key] = @()
                        $health.Clear()
                        if ($settings.TriggerFailover) {
                            Request-ConnectionGuardFailover -Runtime $runtime -Reason ([string]$decision.Reason) -CooldownSec ([int]$settings.FailoverCooldownSec)
                        }
                        continue
                    }
                    $url = [string]$decision.ProxyUrl
                    if (-not $health.ContainsKey($url)) {
                        $health[$url] = [pscustomobject]@{ TcpFails = 0; ProbeFails = 0; LastProbeAt = [datetime]::MinValue; LastTcpOk = $true }
                    }
                    $h = $health[$url]
                    $tcpOk = Test-ProxyTcpFast -Url $url -TimeoutMs ([int]$settings.TcpTimeoutMs)
                    $h.LastTcpOk = $tcpOk
                    if ($tcpOk) { $h.TcpFails = 0 } else { $h.TcpFails = [int]$h.TcpFails + 1 }
                    $unhealthy = $false
                    $reason = ''
                    if ($h.TcpFails -ge [int]$settings.TcpFailureThreshold) {
                        $unhealthy = $true
                        $reason = 'tcp-failed'
                    } elseif (($now - $h.LastProbeAt).TotalMilliseconds -ge [double]$settings.ProbeIntervalMs) {
                        $h.LastProbeAt = $now
                        $probeOk = Test-ProxyHttpProbe -ProxyUrl $url -ProbeUrl ([string]$settings.ProbeUrl) -TimeoutMs ([int]$settings.ProbeTimeoutMs) -ConnectTimeoutMs ([int]$settings.ProbeConnectTimeoutMs)
                        if ($probeOk) { $h.ProbeFails = 0 } else { $h.ProbeFails = [int]$h.ProbeFails + 1 }
                        if ($h.ProbeFails -ge [int]$settings.ProbeFailureThreshold) {
                            $unhealthy = $true
                            $reason = 'probe-failed'
                        }
                    }
                    if ($unhealthy) {
                        $killed = Stop-ProtectedAppProcesses -AppKey $key -Processes $procs
                        $kills++
                        $lastKillAt = $now.ToString('o')
                        $lastKillApps = @($key)
                        $lastKillReason = $reason
                        $lastKillProxy = $url
                        Write-Log 'kill-switch-kill' @{ app = $key; reason = $reason; proxy = $url; count = $killed }
                        $groups[$key] = @()
                        $health.Remove($url)
                        $needFailover = ($decision.Reason -eq 'system') -or ($globalMode -ne 'proxy') -or ([string]$globalActive -ieq $url)
                        if ($settings.TriggerFailover -and $needFailover) {
                            Request-ConnectionGuardFailover -Runtime $runtime -Reason $reason -CooldownSec ([int]$settings.FailoverCooldownSec)
                        }
                        continue
                    }
                }
            }
            if ($runtime.Proc) {
                try { if ($runtime.Proc.HasExited) { $runtime.Proc = $null } } catch { $runtime.Proc = $null }
            }
            if ($Once -or ($now - $lastStateWrite).TotalMilliseconds -ge 2000) {
                $lastStateWrite = $now
                $monitored = New-Object System.Collections.ArrayList
                foreach ($u in @($health.Keys)) {
                    $h = $health[$u]
                    [void]$monitored.Add([ordered]@{
                        url        = [string]$u
                        tcpOk      = [bool]$h.LastTcpOk
                        tcpFails   = [int]$h.TcpFails
                        probeFails = [int]$h.ProbeFails
                    })
                }
                $payload = [ordered]@{
                    pid             = $selfPid
                    startedAt       = $startedAt
                    heartbeatAt     = $now.ToString('o')
                    enabled         = [bool]$settings.Enabled
                    apps            = [ordered]@{
                        claude = @($groups.claude | ForEach-Object { [int]$_.Id })
                        codex  = @($groups.codex | ForEach-Object { [int]$_.Id })
                    }
                    monitored       = @($monitored)
                    kills           = $kills
                    lastKillAt      = $lastKillAt
                    lastKillApps    = @($lastKillApps)
                    lastKillReason  = $lastKillReason
                    lastKillProxy   = $lastKillProxy
                }
                if (-not $Once) { Write-FailoverJsonFile -Path $pidPath -Data $payload }
            }
            if ($Once) { return $payload }
            if (-not $anyApps) { Start-Sleep -Milliseconds 600 } else { Start-Sleep -Milliseconds ([int]$settings.LoopDelayMs) }
        }
    } finally {
        if (-not $Once) {
            try {
                $current = Read-FailoverJsonFile -Path $pidPath
                if ($current -and ([int]$current.pid -eq $selfPid)) { Remove-Item $pidPath -Force -ErrorAction SilentlyContinue }
            } catch { }
            Write-Log 'kill-switch-stop' @{ pid = $selfPid }
        }
    }
}

function Get-ConnectionGuardStatus {
    $settings = Get-ConnectionGuardSettings
    $state = Read-FailoverJsonFile -Path (Get-ConnectionGuardStatePath)
    $running = $false
    $heartbeatAge = $null
    if ($state) {
        try {
            $proc = Get-CimInstance Win32_Process -Filter ("ProcessId=" + [int]$state.pid) -ErrorAction SilentlyContinue
            if ($proc -and ([string]$proc.CommandLine -match 'launcher\.ps1.*-Action\s+watchdog')) { $running = $true }
        } catch { }
        try { $heartbeatAge = [math]::Round(((Get-Date) - [datetime]::Parse([string]$state.heartbeatAt)).TotalSeconds, 1) } catch { }
    }
    $fresh = $running -and ($null -ne $heartbeatAge -and $heartbeatAge -lt 10)
    $apps = @()
    if ($state -and $state.apps) {
        $apps = @($state.apps.claude) + @($state.apps.codex)
    }
    return [ordered]@{
        enabled            = [bool]$settings.Enabled
        running            = [bool]$fresh
        pid                = if ($state) { [int]$state.pid } else { 0 }
        heartbeatAt        = if ($state) { [string]$state.heartbeatAt } else { '' }
        heartbeatAgeSec    = $heartbeatAge
        kills              = if ($state) { [int]$state.kills } else { 0 }
        lastKillAt         = if ($state) { [string]$state.lastKillAt } else { '' }
        lastKillApps       = if ($state) { @($state.lastKillApps) } else { @() }
        lastKillReason     = if ($state) { [string]$state.lastKillReason } else { '' }
        lastKillProxy      = if ($state) { [string]$state.lastKillProxy } else { '' }
        monitored          = if ($state) { @($state.monitored) } else { @() }
        protectedAppPids   = @($apps)
    }
}

# ---------------------------------------------------------------------------
# 守护进程管理
# ---------------------------------------------------------------------------

function Get-ConnectionGuardTaskName { return 'AI-Desktop-Guard-KillSwitch' }

function Get-ConnectionGuardRunValueName { return 'AI-Desktop-Guard-KillSwitch' }

function Get-ConnectionGuardStartupScriptPath { return (Join-Path $ScriptRoot 'bin\start-watchdog.vbs') }

function Get-ConnectionGuardCommandLine {
    $launcher = Join-Path $ScriptRoot 'launcher.ps1'
    return ('powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Action watchdog -NonInteractive' -f $launcher)
}

function Start-ConnectionGuardProcess {
    $status = Get-ConnectionGuardStatus
    if ($status.running) {
        Write-Host ("断线自动切断守护已在运行（PID {0}）。" -f $status.pid) -ForegroundColor Green
        return [int]$status.pid
    }
    if ($status.pid -gt 0) {
        try {
            $old = Get-CimInstance Win32_Process -Filter ("ProcessId=" + [int]$status.pid) -ErrorAction SilentlyContinue
            if ($old -and ([string]$old.CommandLine -match 'launcher\.ps1.*-Action\s+watchdog')) { Stop-Process -Id ([int]$status.pid) -Force -ErrorAction SilentlyContinue }
        } catch { }
    }
    $launcher = Join-Path $ScriptRoot 'launcher.ps1'
    $argLine = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $launcher + '" -Action watchdog -NonInteractive'
    $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 1300
    Write-Host ("断线自动切断守护已启动（PID {0}）。" -f $proc.Id) -ForegroundColor Green
    return [int]$proc.Id
}

function Stop-ConnectionGuardProcess {
    $state = Read-FailoverJsonFile -Path (Get-ConnectionGuardStatePath)
    $stopped = $false
    if ($state -and $state.pid) {
        try {
            $proc = Get-CimInstance Win32_Process -Filter ("ProcessId=" + [int]$state.pid) -ErrorAction SilentlyContinue
            if ($proc -and ([string]$proc.CommandLine -match 'launcher\.ps1.*-Action\s+watchdog')) {
                Stop-Process -Id ([int]$state.pid) -Force -ErrorAction SilentlyContinue
                $stopped = $true
            }
        } catch { }
    }
    Remove-Item (Get-ConnectionGuardStatePath) -Force -ErrorAction SilentlyContinue
    if ($stopped) { Write-Host '断线自动切断守护已停止。' -ForegroundColor Yellow }
    else { Write-Host '断线自动切断守护当前未运行。' -ForegroundColor Gray }
    return $stopped
}

function Invoke-KillSwitchInstall {
    $vbs = Get-ConnectionGuardStartupScriptPath
    if (-not (Test-Path $vbs)) { throw "缺少断线守护启动脚本：$vbs" }
    $runValue = 'wscript.exe "' + $vbs + '"'
    Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name (Get-ConnectionGuardRunValueName) -Value $runValue -Type String
    try { & schtasks.exe /Delete /TN (Get-ConnectionGuardTaskName) /F 2>$null | Out-Null } catch { }
    Write-Log 'kill-switch-install' @{ task = (Get-ConnectionGuardRunValueName); value = $runValue }
    Write-Host '已安装登录自启项（HKCU Run），登录 Windows 后自动启动断线守护。' -ForegroundColor Green
    [void](Start-ConnectionGuardProcess)
    return 0
}

function Invoke-KillSwitchRemove {
    [void](Stop-ConnectionGuardProcess)
    Remove-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name (Get-ConnectionGuardRunValueName) -ErrorAction SilentlyContinue
    try { & schtasks.exe /Delete /TN (Get-ConnectionGuardTaskName) /F 2>$null | Out-Null } catch { }
    Write-Log 'kill-switch-remove' @{ task = (Get-ConnectionGuardRunValueName) }
    Write-Host '已移除断线守护的登录自启项。' -ForegroundColor Green
    return 0
}

function Invoke-KillSwitchStatusAction {
    $status = Get-ConnectionGuardStatus
    Write-Host ''
    Write-Host '== 断线自动切断状态 ==' -ForegroundColor Cyan
    Write-Host ("  配置启用：{0}    守护运行：{1}    PID：{2}" -f $status.enabled, $status.running, $status.pid) -ForegroundColor White
    if ($status.heartbeatAgeSec -ne $null) { Write-Host ("  最近心跳：{0} 秒前" -f $status.heartbeatAgeSec) -ForegroundColor DarkGray }
    Write-Host ("  累计切断：{0} 次" -f $status.kills) -ForegroundColor Gray
    if ($status.lastKillAt) { Write-Host ("  最近切断：{0} · {1} · {2} · {3}" -f $status.lastKillAt, (@($status.lastKillApps) -join ','), $status.lastKillReason, $status.lastKillProxy) -ForegroundColor DarkGray }
    if (@($status.protectedAppPids).Count -gt 0) { Write-Host ("  受保护应用 PID：{0}" -f (@($status.protectedAppPids) -join ', ')) -ForegroundColor DarkGray }
    if (@($status.monitored).Count -gt 0) {
        Write-Host '  正在监控的代理：' -ForegroundColor DarkGray
        foreach ($m in @($status.monitored)) {
            Write-Host ("    - {0} tcpOk={1} tcpFails={2} probeFails={3}" -f $m.url, $m.tcpOk, $m.tcpFails, $m.probeFails) -ForegroundColor DarkGray
        }
    }
    return 0
}
