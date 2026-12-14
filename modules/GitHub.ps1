$GithubBackupPath = Join-Path $StateDir 'github-backup.json'
$GithubTestPath = Join-Path $StateDir 'github-test.json'
$GithubSettings = @('http.proxy', 'https.proxy', 'http.lowSpeedLimit', 'http.lowSpeedTime', 'protocol.version')

function Get-GitGlobal {
    param([string]$Name)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $value = & git config --global --get $Name 2>$null } finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { return $null }
    return [string]$value
}
function Set-GitGlobal {
    param([string]$Name, [AllowNull()][string]$Value)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($null -eq $Value) { & git config --global --unset-all $Name 2>$null | Out-Null }
        else { & git config --global $Name $Value 2>$null | Out-Null }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    if ($null -ne $Value -and $code -ne 0) { throw "无法写入 Git 全局配置 $Name" }
}
function Get-GithubConnect {
    $candidates = @()
    try {
        $git = (Get-Command git -ErrorAction Stop).Source
        $root = Split-Path -Parent (Split-Path -Parent $git)
        $candidates += Join-Path $root 'mingw64\bin\connect.exe'
    } catch { }
    $candidates += Join-Path $env:ProgramFiles 'Git\mingw64\bin\connect.exe'
    foreach ($candidate in $candidates | Select-Object -Unique) {
        if ($candidate -and (Test-Path $candidate)) { return $candidate }
    }
    return $null
}
function Get-GithubBackup {
    if (-not (Test-Path $GithubBackupPath)) { return $null }
    try { return [IO.File]::ReadAllText($GithubBackupPath, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { return $null }
}
function Get-GithubLastTest {
    if (-not (Test-Path $GithubTestPath)) { return $null }
    try { return [IO.File]::ReadAllText($GithubTestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { return $null }
}
function Get-GithubStatus {
    $sshPath = Join-Path $HOME '.ssh\config'
    $ssh = if (Test-Path $sshPath) { [IO.File]::ReadAllText($sshPath, [Text.Encoding]::UTF8) } else { '' }
    $connect = Get-GithubConnect
    $proxy = Resolve-ProxyUrl
    return [pscustomobject]@{
        GitInstalled = [bool](Get-Command git -ErrorAction SilentlyContinue)
        Proxy        = $proxy
        HttpProxy    = Get-GitGlobal 'http.proxy'
        HttpsProxy   = Get-GitGlobal 'https.proxy'
        Protocol     = Get-GitGlobal 'protocol.version'
        ConnectPath  = $connect
        ConnectFound = [bool]$connect
        SshOptimized = ($ssh -match '(?m)^\s*HostName\s+ssh\.github\.com\s*$' -and $ssh -match '(?m)^\s*Port\s+443\s*$' -and $ssh -match '(?m)^\s*ProxyCommand\s+.*connect\.exe')
        BackupExists = [bool](Get-GithubBackup)
        LastTest     = Get-GithubLastTest
    }
}
function Invoke-GithubOptimize {
    $proxy = Resolve-ProxyUrl
    if (-not $proxy) { throw '没有可用的 Veee HTTP 代理。' }
    $uri = [Uri]$proxy
    if (-not (Test-TcpPort -HostName $uri.Host -Port $uri.Port -TimeoutMs 1500)) { throw 'Veee 代理端口不可连接，请先启动 Veee。' }
    $connect = Get-GithubConnect
    if (-not $connect) { throw '没有找到 Git for Windows 自带的 connect.exe，无法安全配置 SSH 代理。' }

    $backup = Get-GithubBackup
    if (-not $backup -or -not $backup.active) {
        $values = [ordered]@{}
        foreach ($name in $GithubSettings) { $values[$name] = Get-GitGlobal $name }
        $sshPath = Join-Path $HOME '.ssh\config'
        $backup = [pscustomobject]@{
            active           = $true
            capturedAt       = (Get-Date).ToString('o')
            git              = $values
            sshConfigExisted = Test-Path $sshPath
            sshConfig        = if (Test-Path $sshPath) { [IO.File]::ReadAllText($sshPath, [Text.Encoding]::UTF8) } else { '' }
        }
        [IO.File]::WriteAllText($GithubBackupPath, ($backup | ConvertTo-Json -Depth 7), (New-Object Text.UTF8Encoding $false))
    }

    Set-GitGlobal 'http.proxy' $proxy
    Set-GitGlobal 'https.proxy' $proxy
    Set-GitGlobal 'http.lowSpeedLimit' '1000'
    Set-GitGlobal 'http.lowSpeedTime' '30'
    Set-GitGlobal 'protocol.version' '2'

    $sshPath = Join-Path $HOME '.ssh\config'
    $sshDir = Split-Path -Parent $sshPath
    if (-not (Test-Path $sshDir)) { New-Item -ItemType Directory -Path $sshDir -Force | Out-Null }
    $current = if (Test-Path $sshPath) { [IO.File]::ReadAllText($sshPath, [Text.Encoding]::UTF8) } else { '' }
    $identity = '~/.ssh/id_ed25519'
    if ($current -match '(?m)^\s*IdentityFile\s+(.+?)\s*$') { $identity = $Matches[1].Trim('"') }
    $connectPath = $connect.Replace('\', '/')
    $proxyAddress = if ($uri.Host.Contains(':')) { "[$($uri.Host)]:$($uri.Port)" } else { "$($uri.Host):$($uri.Port)" }
    $block = @"
Host github.com
  HostName ssh.github.com
  Port 443
  User git
  ProxyCommand "$connectPath" -H $proxyAddress %h %p
  IdentityFile $identity
  IdentitiesOnly yes
  ConnectTimeout 12
  ServerAliveInterval 30
  ServerAliveCountMax 3
  StrictHostKeyChecking accept-new
"@
    $pattern = '(?ms)^Host\s+github\.com\s*\r?\n.*?(?=^Host\s+|\z)'
    if ($current -match $pattern) { $updated = [regex]::Replace($current, $pattern, $block + "`n") }
    else { $updated = $current.TrimEnd() + $(if ($current.Trim()) { "`n`n" } else { '' }) + $block + "`n" }
    [IO.File]::WriteAllText($sshPath, $updated, (New-Object Text.UTF8Encoding $false))
    $backup.active = $true
    $backup | Add-Member -NotePropertyName optimizedAt -NotePropertyValue (Get-Date).ToString('o') -Force
    [IO.File]::WriteAllText($GithubBackupPath, ($backup | ConvertTo-Json -Depth 7), (New-Object Text.UTF8Encoding $false))
    Write-Log 'github-optimize' @{ proxy = $proxy; ssh = 'ssh.github.com:443'; https = $true }
    return (Invoke-GithubTest)
}
function Invoke-GithubRestore {
    $backup = Get-GithubBackup
    if (-not $backup) { throw '没有找到 GitHub 优化前的备份。' }
    foreach ($name in $GithubSettings) { Set-GitGlobal $name $backup.git.$name }
    $sshPath = Join-Path $HOME '.ssh\config'
    if ($backup.sshConfigExisted) { [IO.File]::WriteAllText($sshPath, [string]$backup.sshConfig, (New-Object Text.UTF8Encoding $false)) }
    elseif (Test-Path $sshPath) { Remove-Item $sshPath -Force }
    $backup.active = $false
    $backup | Add-Member -NotePropertyName restoredAt -NotePropertyValue (Get-Date).ToString('o') -Force
    [IO.File]::WriteAllText($GithubBackupPath, ($backup | ConvertTo-Json -Depth 7), (New-Object Text.UTF8Encoding $false))
    Write-Log 'github-restore' @{ restored = $true }
    return 0
}
function Invoke-GithubTest {
    $status = Get-GithubStatus
    if (-not $status.GitInstalled) { throw '没有安装 Git。' }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $httpsOutput = & git ls-remote https://github.com/git/git.git HEAD 2>$null
        $httpsCode = $LASTEXITCODE; $watch.Stop(); $httpsMs = $watch.ElapsedMilliseconds
        $watch.Restart()
        $sshOutput = & ssh -T -o BatchMode=yes -o ConnectTimeout=12 git@github.com 2>&1
        $sshCode = $LASTEXITCODE; $watch.Stop(); $sshMs = $watch.ElapsedMilliseconds
    } finally { $ErrorActionPreference = $previous }
    $sshText = $sshOutput | Out-String
    $result = [pscustomobject]@{
        At       = (Get-Date).ToString('o')
        HttpsOk  = ($httpsCode -eq 0 -and $httpsOutput)
        HttpsMs  = $httpsMs
        SshOk    = ($sshText -match 'successfully authenticated')
        SshMs    = $sshMs
        Proxy    = $status.Proxy
        SshRoute = if ($status.SshOptimized) { 'ssh.github.com:443 via Veee' } else { 'github.com:22 direct' }
    }
    $result | Add-Member -NotePropertyName Ok -NotePropertyValue ([bool]($result.HttpsOk -and $result.SshOk)) -Force
    $json = $result | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText($GithubTestPath, $json, (New-Object Text.UTF8Encoding $false))
    if ($StatusFile) { [IO.File]::WriteAllText($StatusFile, $json, (New-Object Text.UTF8Encoding $false)) }
    Write-Log 'github-test' @{ ok = $result.Ok; httpsMs = $httpsMs; sshMs = $sshMs; sshRoute = $result.SshRoute }
    if ($result.Ok) { return 0 } else { return 4 }
}
