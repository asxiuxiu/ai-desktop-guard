#requires -Version 5.1
$ErrorActionPreference = 'Stop'

try {
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $OutputEncoding = [Text.Encoding]::UTF8
} catch { }

$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$XamlPath = Join-Path $Root 'app\ui.xaml'
$AppPath = Join-Path $Root 'app\GuardApp.ps1'

$script:Passed = 0
$script:Failed = 0
$script:Skipped = 0
$script:Failures = New-Object System.Collections.ArrayList

function Assert-True {
    param($Condition, [string]$Message = '条件不成立')
    if (-not $Condition) { throw $Message }
}
function Assert-Equal {
    param($Actual, $Expected, [string]$Message = '')
    if ($Actual -ne $Expected) {
        $detail = "期望 '$Expected'，实际 '$Actual'"
        if ($Message) { $detail = "$Message（$detail）" }
        throw $detail
    }
}
function Assert-Throws {
    param([scriptblock]$Block, [string]$Pattern = '')
    $threw = $false; $message = ''
    try { & $Block | Out-Null } catch { $threw = $true; $message = $_.Exception.Message }
    if (-not $threw) { throw '预期抛出异常，但未抛出' }
    if ($Pattern -and $message -notmatch $Pattern) { throw "异常信息不匹配：$message" }
}
function Assert-Contains {
    param($Collection, $Item, [string]$Message = '')
    if (@($Collection) -notcontains $Item) {
        if ($Message) { throw "$Message：未找到 $Item" }
        throw "未找到 $Item"
    }
}
function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Passed++
        Write-Host ("  [PASS] {0}" -f $Name) -ForegroundColor Green
    } catch {
        $script:Failed++
        $reason = $_.Exception.Message
        [void]$script:Failures.Add("$Name：$reason")
        Write-Host ("  [FAIL] {0}" -f $Name) -ForegroundColor Red
        Write-Host ("         {0}" -f $reason) -ForegroundColor DarkYellow
    }
}
function Skip-Test {
    param([string]$Name, [string]$Reason)
    $script:Skipped++
    Write-Host ("  [SKIP] {0}（{1}）" -f $Name, $Reason) -ForegroundColor Yellow
}

Write-Host ''
Write-Host 'AI 环境守卫 · 自动化自测' -ForegroundColor Cyan
Write-Host ("项目目录：{0}" -f $Root) -ForegroundColor DarkGray

. (Join-Path $Root 'launcher.ps1')
$script:Config = Get-Config

function Get-InternetSettings {
    return [pscustomobject]@{
        ProxyEnable   = 0
        ProxyServer   = ''
        ProxyOverride = ''
        AutoConfigUrl = ''
        Path          = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    }
}
function Test-TcpPort {
    param([string]$HostName, [int]$Port, [int]$TimeoutMs = 1000)
    return $false
}

$TempRoot = Join-Path ([IO.Path]::GetTempPath()) ('aiguard-tests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $TempRoot -Force | Out-Null
$StateDir = $TempRoot
$RoutingBackupPath = Join-Path $TempRoot 'routing-backup.json'
$RouteTestPath = Join-Path $TempRoot 'route-test.json'

try {
    Write-Host ''
    Write-Host '== 配置与规则 ==' -ForegroundColor Cyan

    Test-Case '配置可解析且必要字段完整' {
        Assert-True ($null -ne $script:Config) '配置为空'
        Assert-Equal $script:Config.expected.country 'US'
        Assert-True ($script:Config.proxy.url -match '^http://127\.0\.0\.1:\d+$') "代理地址格式不正确：$($script:Config.proxy.url)"
        Assert-True ([int]$script:Config.routing.pacPort -gt 0) 'pacPort 无效'
        Assert-True (@($script:Config.launch.extraSwitches).Count -gt 0) '缺少启动参数'
    }

    Test-Case '规则文件数量和关键域名符合预期' {
        $direct = @(Get-DirectDomains)
        $proxy = @(Get-ProxyDomains)
        $suffix = @(Get-DirectSuffixes)
        Assert-True ($direct.Count -gt 1500) "国内域名数量偏少：$($direct.Count)"
        Assert-True ($proxy.Count -gt 2000) "海外域名数量偏少：$($proxy.Count)"
        Assert-True ($suffix.Count -gt 20) "国内后缀数量偏少：$($suffix.Count)"
        foreach ($domain in @('kimi.com', 'baidu.com', '12306.cn')) { Assert-Contains $direct $domain '国内直连名单缺少' }
        foreach ($domain in @('github.com', 'claude.ai', 'google.com')) { Assert-Contains $proxy $domain '海外代理名单缺少' }
        Assert-Contains $suffix 'cn' '后缀缺少 .cn'
    }

    Test-Case '国内与海外名单不重叠且域名格式合法' {
        $direct = @(Get-DirectDomains)
        $proxy = @(Get-ProxyDomains)
        $proxySet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($item in $proxy) { [void]$proxySet.Add($item) }
        $overlap = @($direct | Where-Object { $proxySet.Contains($_) })
        Assert-Equal $overlap.Count 0 "国内外名单重叠：$($overlap | Select-Object -First 3)"
        $pattern = '^(?=.{1,253}$)([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$'
        $invalid = @(@($direct + $proxy) | Where-Object { $_ -notmatch $pattern })
        Assert-Equal $invalid.Count 0 "存在非法域名：$($invalid | Select-Object -First 3)"
    }

    Write-Host ''
    Write-Host '== 域名与代理规范化 ==' -ForegroundColor Cyan

    Test-Case 'Normalize-Domain 处理大小写、空格、协议前缀与通配符' {
        Assert-Equal (Normalize-Domain '  Kimi.COM. ') 'kimi.com'
        Assert-Equal (Normalize-Domain 'https://www.Baidu.com/s?wd=1') 'www.baidu.com'
        Assert-Equal (Normalize-Domain '*.Example.org') 'example.org'
        Assert-Equal (Normalize-Domain '.foo.cn') 'foo.cn'
    }

    Test-Case 'Normalize-Domain 拒绝空值、单标签和非法格式' {
        Assert-Throws { Normalize-Domain '' } '请输入'
        Assert-Throws { Normalize-Domain 'localhost' }
        Assert-Throws { Normalize-Domain 'bad domain' }
        Assert-Throws { Normalize-Domain 'example.com/path' }
        Assert-Throws { Normalize-Domain 'http://' }
    }

    Test-Case 'ConvertTo-ProxyUrl 规范化端口与地址' {
        Assert-Equal (ConvertTo-ProxyUrl '127.0.0.1:15236') 'http://127.0.0.1:15236'
        Assert-Equal (ConvertTo-ProxyUrl 'http://127.0.0.1:15236/') 'http://127.0.0.1:15236'
        Assert-Equal (ConvertTo-ProxyUrl 'http=127.0.0.1:7890;socks=127.0.0.1:7891') 'http://127.0.0.1:7890'
        Assert-True ($null -eq (ConvertTo-ProxyUrl '')) '空代理应返回 null'
        Assert-True ($null -eq (ConvertTo-ProxyUrl 'not a url')) '非法代理应返回 null'
    }

    Write-Host ''
    Write-Host '== 地区与分流规则 ==' -ForegroundColor Cyan

    Test-Case '地区键按国家与州/省判定' {
        $ca1 = [pscustomobject]@{ Country = 'US'; Region = 'California'; Ip = '1.1.1.1' }
        $ca2 = [pscustomobject]@{ Country = 'US'; Region = 'California'; Ip = '2.2.2.2' }
        $tx = [pscustomobject]@{ Country = 'US'; Region = 'Texas'; Ip = '3.3.3.3' }
        $noRegion = [pscustomobject]@{ Country = 'JP'; Region = ''; Ip = '4.4.4.4' }
        Assert-Equal (Get-RegionKey $ca1) 'US|California'
        Assert-Equal (Get-RegionKey $ca1) (Get-RegionKey $ca2)
        Assert-True ((Get-RegionKey $ca1) -ne (Get-RegionKey $tx)) '不同州不应视为同地区'
        Assert-Equal (Get-RegionKey $noRegion) 'JP'
        Assert-Equal (Get-RegionKey $null) ''
        Assert-Equal (Get-RegionName $ca1) 'California, US'
        Assert-Equal (Get-RegionName $null) '未知地区'
    }

    Test-Case '绕过规则包含本机、核心域名与国内后缀' {
        $expanded = @(Expand-BypassDomains @('kimi.com'))
        foreach ($item in @('localhost', '127.0.0.1', '::1', '<local>', 'kimi.com', '*.kimi.com')) { Assert-Contains $expanded $item }
        Assert-Equal $expanded.Count 6
        $appRules = @(Get-AppBypassRules)
        foreach ($item in @('*.kimi.com', '*.moonshot.cn', '*.cn')) { Assert-Contains $appRules $item }
        $systemRules = @(Get-SystemBypassRules)
        foreach ($item in @('localhost', '*.kimi.com', '*.cn')) { Assert-Contains $systemRules $item }
        $noProxy = @(Get-NoProxyRules)
        foreach ($item in @('localhost', 'kimi.com', '.cn', 'api.kimi.com')) { Assert-Contains $noProxy $item }
        Assert-True (($noProxy -join ',').Length -lt 8000) "NO_PROXY 过长，可能超过 Windows 环境变量上限：$(($noProxy -join ',').Length)"
        Assert-True ($noProxy -notcontains 'github.com') '海外域名不应写入 NO_PROXY'
    }

    Test-Case 'PAC 地址使用配置端口' {
        Assert-Equal (Get-PacUrl) ("http://127.0.0.1:{0}/proxy.pac" -f [int]$script:Config.routing.pacPort)
    }

    Test-Case 'Build-LaunchArguments 注入代理与绕过参数' {
        if (Test-Path $RoutingBackupPath) { Remove-Item $RoutingBackupPath -Force }
        $args = Build-LaunchArguments
        Assert-True ($args.Contains('--proxy-server=' + [string]$script:Config.proxy.url)) '缺少代理服务器参数'
        $bypassMatch = [regex]::Match($args, '--proxy-bypass-list="([^"]*)"')
        Assert-True $bypassMatch.Success '缺少绕过列表参数'
        $bypassItems = @($bypassMatch.Groups[1].Value -split ';')
        Assert-Equal $bypassItems.Count 3 "分流关闭时绕过列表不正确：$($bypassMatch.Groups[1].Value)"
        foreach ($item in @('localhost', '127.0.0.1', '::1')) { Assert-Contains $bypassItems $item }
        foreach ($switch in @('--disable-quic', '--dns-prefetch-disable', '--accept-lang=en-US,en')) {
            Assert-True ($args.Contains($switch)) "缺少启动参数 $switch"
        }
        [IO.File]::WriteAllText($RoutingBackupPath, '{"active":true}', (New-Object Text.UTF8Encoding $false))
        try {
            $routed = Build-LaunchArguments
            Assert-True ($routed.Contains('*.kimi.com')) '分流开启时缺少核心绕过域名'
            Assert-True ($routed.Contains('*.cn')) '分流开启时缺少国内后缀绕过'
        } finally { Remove-Item $RoutingBackupPath -Force -ErrorAction SilentlyContinue }
    }

    Write-Host ''
    Write-Host '== PAC 生成与执行 ==' -ForegroundColor Cyan

    Test-Case 'Write-PacFile 生成包含完整规则的本机 PAC' {
        $StateDir = Join-Path $TempRoot 'pac'
        New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
        Write-PacFile
        $pacPath = Join-Path $StateDir 'aiguard.pac'
        Assert-True (Test-Path $pacPath) 'PAC 文件未生成'
        $content = [IO.File]::ReadAllText($pacPath, [Text.Encoding]::UTF8)
        Assert-True ($content.Contains('function FindProxyForURL')) 'PAC 缺少 FindProxyForURL'
        Assert-True ($content.Contains('Object.create(null)')) 'PAC 未使用无原型哈希表'
        $proxyUri = [Uri]$script:Config.proxy.url
        Assert-True ($content.Contains(('PROXY {0}:{1}' -f $proxyUri.Host, $proxyUri.Port))) 'PAC 代理地址不正确'
        Assert-True ($content.Contains('"kimi.com"')) 'PAC 缺少核心直连域名'
        Assert-True ($content.Contains('"github.com"')) 'PAC 缺少海外代理域名'
    }

    $Node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $Node) {
        Skip-Test 'PAC 路由判定（Node 实际执行）' '未安装 node'
    } else {
        Test-Case 'PAC 路由判定（Node 实际执行）' {
            $StateDir = Join-Path $TempRoot 'pac'
            $pacPath = Join-Path $StateDir 'aiguard.pac'
            Assert-True (Test-Path $pacPath) '缺少上一步生成的 PAC 文件'
            $harnessPath = Join-Path $TempRoot 'pac-harness.js'
            $harness = @'
const fs = require('fs');
const vm = require('vm');
const pacPath = process.argv[2];
const casesPath = process.argv[3];
const code = fs.readFileSync(pacPath, 'utf8');
const sandbox = { isPlainHostName(host) { return host.indexOf('.') === -1; } };
vm.createContext(sandbox);
vm.runInContext(code, sandbox);
const cases = JSON.parse(fs.readFileSync(casesPath, 'utf8'));
let failed = 0;
for (const item of cases) {
  const actual = sandbox.FindProxyForURL('http://' + item.host + '/', item.host);
  if (actual !== item.expect) {
    console.error('PAC mismatch for ' + item.host + ': expected ' + item.expect + ', got ' + actual);
    failed++;
  }
}
if (failed > 0) process.exit(1);
console.log('ok ' + cases.length);
'@
            [IO.File]::WriteAllText($harnessPath, $harness, (New-Object Text.UTF8Encoding $false))
            $proxyUri = [Uri]$script:Config.proxy.url
            $proxyRule = "PROXY $($proxyUri.Host):$($proxyUri.Port)"
            $cases = @(
                [pscustomobject]@{ host = 'www.kimi.com'; expect = 'DIRECT' },
                [pscustomobject]@{ host = 'kimi.com'; expect = 'DIRECT' },
                [pscustomobject]@{ host = 'api.moonshot.cn'; expect = 'DIRECT' },
                [pscustomobject]@{ host = 'www.baidu.com'; expect = 'DIRECT' },
                [pscustomobject]@{ host = 'www.12306.cn'; expect = 'DIRECT' },
                [pscustomobject]@{ host = 'some-random-site.cn'; expect = 'DIRECT' },
                [pscustomobject]@{ host = 'WWW.KIMI.COM.'; expect = 'DIRECT' },
                [pscustomobject]@{ host = 'localhost'; expect = 'DIRECT' },
                [pscustomobject]@{ host = 'intranet'; expect = 'DIRECT' },
                [pscustomobject]@{ host = 'github.com'; expect = $proxyRule },
                [pscustomobject]@{ host = 'api.github.com'; expect = $proxyRule },
                [pscustomobject]@{ host = 'claude.ai'; expect = $proxyRule },
                [pscustomobject]@{ host = 'www.google.com'; expect = $proxyRule }
            )
            $casesPath = Join-Path $TempRoot 'pac-cases.json'
            [IO.File]::WriteAllText($casesPath, (ConvertTo-Json -InputObject $cases -Depth 4), (New-Object Text.UTF8Encoding $false))
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try { $output = (& node $harnessPath $pacPath $casesPath 2>&1 | Out-String).Trim(); $code = $LASTEXITCODE }
            finally { $ErrorActionPreference = $previous }
            Assert-Equal $code 0 "PAC 判定失败：$output"
        }
    }

    Write-Host ''
    Write-Host '== 检测加速与缓存 ==' -ForegroundColor Cyan

    Test-Case 'ConvertTo-CurlArgument 处理空格与引号' {
        Assert-Equal (ConvertTo-CurlArgument '--max-time') '--max-time'
        Assert-Equal (ConvertTo-CurlArgument 'http://127.0.0.1:15236') 'http://127.0.0.1:15236'
        Assert-Equal (ConvertTo-CurlArgument '*') '*'
        Assert-Equal (ConvertTo-CurlArgument 'a b') '"a b"'
        Assert-Equal (ConvertTo-CurlArgument 'say "hi"') '"say \"hi\""'
    }

    Test-Case 'ConvertFrom-IpResponse 解析三家 IP 服务的返回' {
        $whoRaw = '{"success":true,"ip":"23.165.184.70","country_code":"US","country":"United States","city":"Los Angeles","region":"California","timezone":{"id":"America/Los_Angeles"},"connection":{"isp":"Back Waves Limited"}}'
        $who = ConvertFrom-IpResponse -Source 'ipwho' -Raw $whoRaw
        Assert-Equal $who.Ip '23.165.184.70'
        Assert-Equal $who.Country 'US'
        Assert-Equal $who.CountryName 'United States'
        Assert-Equal $who.Region 'California'
        Assert-Equal $who.Timezone 'America/Los_Angeles'
        Assert-Equal $who.Org 'Back Waves Limited'
        Assert-Equal $who.Source 'ipwho'

        $apiRaw = '{"ip":"1.2.3.4","country_code":"US","country_name":"United States","city":"LA","region":"California","timezone":"America/Los_Angeles","org":"Test"}'
        $api = ConvertFrom-IpResponse -Source 'ipapi' -Raw $apiRaw
        Assert-Equal $api.Ip '1.2.3.4'
        Assert-Equal $api.CountryName 'United States'
        Assert-Equal $api.Source 'ipapi'

        $infoRaw = '{"ip":"5.6.7.8","country":"US","city":"LA","region":"California","timezone":"America/Los_Angeles","org":"Test"}'
        $info = ConvertFrom-IpResponse -Source 'ipinfo' -Raw $infoRaw
        Assert-Equal $info.Ip '5.6.7.8'
        Assert-Equal $info.Source 'ipinfo'

        Assert-True ($null -eq (ConvertFrom-IpResponse -Source 'ipwho' -Raw 'not json')) '非法 JSON 应返回 null'
        Assert-True ($null -eq (ConvertFrom-IpResponse -Source 'ipwho' -Raw '{"success":false}')) '失败响应应返回 null'
        Assert-True ($null -eq (ConvertFrom-IpResponse -Source 'ipinfo' -Raw '')) '空响应应返回 null'
    }

    Test-Case 'ConvertFrom-FraudResponses 解析信誉与类型标记' {
        $fraud = ConvertFrom-FraudResponses -Scamalytics '<div>Fraud Score: 42</div>' -IpApiRaw '{"status":"success","hosting":true,"proxy":false,"isp":"Test ISP"}'
        Assert-Equal $fraud.Score 42
        Assert-Equal $fraud.Hosting $true
        Assert-Equal $fraud.ProxyFlag $false
        Assert-Equal $fraud.Isp 'Test ISP'
        $empty = ConvertFrom-FraudResponses -Scamalytics '' -IpApiRaw ''
        Assert-True ($null -eq $empty.Score) '缺少评分时应为 null'
        Assert-True ($null -eq $empty.Hosting) '缺少类型标记时应为 null'
    }

    Test-Case 'ConvertFrom-DnsResponse 解析 DNS 出口' {
        $dns = ConvertFrom-DnsResponse -Raw '{"dns":{"ip":"9.9.9.9","geo":"United States - Quad9"}}'
        Assert-Equal $dns.Ip '9.9.9.9'
        Assert-Equal $dns.Geo 'United States - Quad9'
        Assert-True ($null -eq (ConvertFrom-DnsResponse -Raw '')) '空响应应返回 null'
        Assert-True ($null -eq (ConvertFrom-DnsResponse -Raw '{"error":true}')) '缺少 dns 字段应返回 null'
    }

    Test-Case 'ConvertFrom-DateHeader 解析时钟偏差' {
        $future = [DateTimeOffset]::UtcNow.AddSeconds(120).ToString('R')
        $skew = ConvertFrom-DateHeader -Headers ("HTTP/1.1 200 OK`r`nDate: $future`r`nConnection: keep-alive")
        Assert-True ($skew -ge 110 -and $skew -le 140) "时钟偏差解析异常：$skew"
        Assert-True ($null -eq (ConvertFrom-DateHeader -Headers 'HTTP/1.1 200 OK')) '缺少 Date 头应返回 null'
        Assert-True ($null -eq (ConvertFrom-DateHeader -Headers 'Date: invalid')) '非法日期应返回 null'
        Assert-True ($null -eq (ConvertFrom-DateHeader -Headers '')) '空响应应返回 null'
    }

    Test-Case 'Get-TimestampAgeSeconds 计算缓存年龄' {
        Assert-True ($null -eq (Get-TimestampAgeSeconds '')) '空时间应为 null'
        Assert-True ($null -eq (Get-TimestampAgeSeconds 'not-a-date')) '非法时间应为 null'
        Assert-True ($null -eq (Get-TimestampAgeSeconds ((Get-Date).AddMinutes(5).ToString('o')))) '未来时间应为 null'
        $age = Get-TimestampAgeSeconds ((Get-Date).AddSeconds(-30).ToString('o'))
        Assert-True ($null -ne $age -and $age -ge 25 -and $age -lt 60) "缓存年龄异常：$age"
    }

    Test-Case '探测缓存命中时不重新联网' {
        $cacheDir = Join-Path $TempRoot 'probe-cache'
        New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
        $StateDir = $cacheDir
        $payload = [ordered]@{
            At       = (Get-Date).ToString('o')
            ProxyOk  = $true
            ProxyUrl = $script:Config.proxy.url
            Ip       = [pscustomobject]@{ Ip = '23.165.184.70'; Country = 'US'; Region = 'California'; Source = 'ipwho' }
            Fraud    = $null
            Dns      = $null
            Skew     = 0
            Direct   = $null
        }
        [IO.File]::WriteAllText((Join-Path $cacheDir 'probe-cache.json'), ($payload | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false))
        $probe = Get-EnvironmentProbe -MaxAge 45
        Assert-True ([bool]$probe.Cached) '应命中缓存'
        Assert-True ([bool]$probe.ProxyOk) '缓存中的代理状态应保留'
        Assert-Equal $probe.Ip.Ip '23.165.184.70'
        Assert-Equal $probe.ProxyUrl $script:Config.proxy.url
    }

    Test-Case '直连域名列表在同进程内复用缓存' {
        $first = @(Get-DirectDomains)
        $second = @(Get-DirectDomains)
        Assert-True ($first.Count -gt 1500) '直连域名数量异常'
        Assert-Equal $second.Count $first.Count
        Assert-Equal $second[0] $first[0]
    }

    Write-Host ''
    Write-Host '== 代理自动容错 ==' -ForegroundColor Cyan

    Test-Case '配置包含代理容错默认项' {
        Assert-True ($null -ne $script:Config.failover) '缺少 failover 配置'
        Assert-True ([bool]$script:Config.failover.enabled) 'failover 未启用'
        Assert-True ([bool]$script:Config.failover.requireRegionMatch) '应默认要求地区匹配'
        Assert-True ([int]$script:Config.failover.probeTimeoutSec -ge 2) '探测超时过短'
        Assert-True (@($script:Config.failover.preferTools).Count -ge 1) '缺少代理优先级'
        Assert-True ([int]$script:Config.failover.localProxyPort -gt 0) '缺少本地容错转发端口'
        Assert-True ([int]$script:Config.failover.localProxyPort -ne [int]$script:Config.routing.pacPort) '本地容错转发端口不能与 PAC 端口相同'
        Assert-True ((Get-FailoverRelayUrl) -match '^http://127\.0\.0\.1:\d+$') '本地容错转发地址格式不正确'
    }

    Test-Case '本地容错转发端口不会成为上游代理候选' {
        $relayUrl = Get-FailoverRelayUrl
        Assert-True ($null -eq (New-FailoverCandidate -Url $relayUrl)) '容错转发端口不应被当成上游代理候选'
        Assert-True ($null -ne (New-FailoverCandidate -Url 'http://127.0.0.1:15236')) '真实代理端口应保留为候选'
        $settings = Get-FailoverSettings
        Assert-Equal ([int]$settings.LocalProxyPort) ([int]$script:Config.failover.localProxyPort)
    }

    Test-Case '代理环境变量优先固定指向本地容错转发器' {
        $relayUrl = Get-FailoverRelayUrl
        $active = 'http://127.0.0.1:15236'
        $alive = Test-FailoverRelayAlive -Port (Get-FailoverRelayPort) -TimeoutMs 120
        $value = Get-FailoverEnvProxyUrl -ActiveUrl $active
        if ($alive) { Assert-Equal $value $relayUrl '转发器存活时环境变量应固定指向它' }
        else { Assert-Equal $value $active '转发器未运行时环境变量应回退到上游代理' }
        $directValue = Get-FailoverEnvProxyUrl -ActiveUrl ''
        Assert-Equal $directValue $(if ($alive) { $relayUrl } else { '' }) '直连兜底时的环境变量应保持稳定'
    }

    Test-Case '固定端口容错转发器直连与上游失效回落可用' {
        if (-not ('AIGuardFailoverRelay' -as [type])) {
            Add-Type -TypeDefinition $script:FailoverRelaySource -Language CSharp
        }
        if (-not ('AIGuardRelayLoopbackProbe' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

public static class AIGuardRelayLoopbackProbe
{
    public static bool Run(int relayPort)
    {
        TcpListener origin = new TcpListener(IPAddress.Loopback, 0);
        origin.Start();
        try
        {
            int originPort = ((IPEndPoint)origin.LocalEndpoint).Port;
            Thread worker = new Thread(delegate()
            {
                try
                {
                    using (TcpClient accepted = origin.AcceptTcpClient())
                    {
                        NetworkStream stream = accepted.GetStream();
                        byte[] buf = new byte[32];
                        stream.Read(buf, 0, buf.Length);
                        byte[] response = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok");
                        stream.Write(response, 0, response.Length);
                    }
                }
                catch { }
            });
            worker.IsBackground = true;
            worker.Start();
            using (TcpClient client = new TcpClient())
            {
                client.ReceiveTimeout = 5000;
                client.SendTimeout = 5000;
                client.Connect(IPAddress.Loopback, relayPort);
                NetworkStream stream = client.GetStream();
                byte[] connect = Encoding.ASCII.GetBytes("CONNECT 127.0.0.1:" + originPort + " HTTP/1.1\r\nHost: 127.0.0.1:" + originPort + "\r\n\r\n");
                stream.Write(connect, 0, connect.Length);
                byte[] header = new byte[512];
                int n = stream.Read(header, 0, header.Length);
                string head = Encoding.ASCII.GetString(header, 0, n);
                if (!head.StartsWith("HTTP/1.1 200")) { return false; }
                byte[] payload = Encoding.ASCII.GetBytes("ping");
                stream.Write(payload, 0, payload.Length);
                byte[] response = new byte[512];
                int r = stream.Read(response, 0, response.Length);
                string text = Encoding.ASCII.GetString(response, 0, r);
                return text.IndexOf("ok", StringComparison.Ordinal) >= 0;
            }
        }
        finally { origin.Stop(); }
    }
}
'@
        }
        $probe = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        $probe.Start()
        $testPort = [int]$probe.LocalEndpoint.Port
        $probe.Stop()
        $testState = Join-Path $TempRoot 'relay-state.json'
        [IO.File]::WriteAllText($testState, '{"mode":"direct","failOpen":true,"activeUrl":""}', (New-Object Text.UTF8Encoding $false))
        $relay = New-Object AIGuardFailoverRelay($testPort, $testState)
        $relay.Start()
        try {
            Start-Sleep -Milliseconds 200
            Assert-True (Test-FailoverRelayAlive -Port $testPort -TimeoutMs 500) '测试转发器未监听'
            Assert-True ([AIGuardRelayLoopbackProbe]::Run($testPort)) '直连模式应能建立隧道'
            [IO.File]::WriteAllText($testState, '{"mode":"proxy","failOpen":false,"activeUrl":"http://127.0.0.1:1"}', (New-Object Text.UTF8Encoding $false))
            Assert-True ([AIGuardRelayLoopbackProbe]::Run($testPort)) '上游失效时应回落直连'
            Assert-True ([long]$relay.DirectFallbacks -ge 1) '应记录上游失效回落'
        } finally {
            $relay.Stop()
            $relay.Dispose()
        }
    }

    Test-Case '长连接隧道空闲超过 15 秒仍保持（回归：Codex 反复重连）' {
        if (-not ('AIGuardFailoverRelay' -as [type])) {
            Add-Type -TypeDefinition $script:FailoverRelaySource -Language CSharp
        }
        if (-not ('AIGuardRelayIdleProbe' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

public static class AIGuardRelayIdleProbe
{
    public static bool Run(int relayPort)
    {
        TcpListener origin = new TcpListener(IPAddress.Loopback, 0);
        origin.Start();
        try
        {
            int originPort = ((IPEndPoint)origin.LocalEndpoint).Port;
            Thread worker = new Thread(delegate()
            {
                try
                {
                    using (TcpClient accepted = origin.AcceptTcpClient())
                    {
                        NetworkStream stream = accepted.GetStream();
                        byte[] buf = new byte[64];
                        byte[] response = Encoding.ASCII.GetBytes("ok");
                        while (true)
                        {
                            int n = stream.Read(buf, 0, buf.Length);
                            if (n <= 0) { break; }
                            stream.Write(response, 0, response.Length);
                            stream.Flush();
                        }
                    }
                }
                catch { }
            });
            worker.IsBackground = true;
            worker.Start();
            using (TcpClient client = new TcpClient())
            {
                client.ReceiveTimeout = 25000;
                client.SendTimeout = 5000;
                client.Connect(IPAddress.Loopback, relayPort);
                NetworkStream stream = client.GetStream();
                byte[] connect = Encoding.ASCII.GetBytes("CONNECT 127.0.0.1:" + originPort + " HTTP/1.1\r\nHost: 127.0.0.1:" + originPort + "\r\n\r\n");
                stream.Write(connect, 0, connect.Length);
                byte[] header = new byte[512];
                int n = stream.Read(header, 0, header.Length);
                string head = Encoding.ASCII.GetString(header, 0, n);
                if (!head.StartsWith("HTTP/1.1 200")) { return false; }
                // 模拟模型长思考：客户端 17 秒完全不发数据，隧道必须保持。
                Thread.Sleep(17000);
                byte[] payload = Encoding.ASCII.GetBytes("ping");
                stream.Write(payload, 0, payload.Length);
                byte[] response = new byte[64];
                int r = stream.Read(response, 0, response.Length);
                string text = Encoding.ASCII.GetString(response, 0, r);
                return text.IndexOf("ok", StringComparison.Ordinal) >= 0;
            }
        }
        finally { origin.Stop(); }
    }
}
'@
        }
        $probe = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        $probe.Start()
        $testPort = [int]$probe.LocalEndpoint.Port
        $probe.Stop()
        $idleState = Join-Path $TempRoot 'relay-idle-state.json'
        [IO.File]::WriteAllText($idleState, '{"mode":"direct","failOpen":true,"activeUrl":""}', (New-Object Text.UTF8Encoding $false))
        $relay = New-Object AIGuardFailoverRelay($testPort, $idleState)
        $relay.Start()
        try {
            Start-Sleep -Milliseconds 200
            Assert-True ([AIGuardRelayIdleProbe]::Run($testPort)) '隧道在 17 秒空闲后被切断，握手阶段的 15 秒超时泄漏到了转发阶段'
        } finally {
            $relay.Stop()
            $relay.Dispose()
        }
    }

    Test-Case '回环代理地址规范化并拒绝非本机地址' {
        $info = Test-LoopbackProxyUrl 'http://localhost:15236/'
        Assert-True ($null -ne $info) 'localhost 应被识别'
        Assert-Equal $info.Url 'http://127.0.0.1:15236'
        Assert-Equal (Test-LoopbackProxyUrl 'http://127.0.0.1:7897').Key '127.0.0.1:7897'
        Assert-True ($null -eq (Test-LoopbackProxyUrl 'http://10.0.0.2:8080')) '应拒绝非回环地址'
        Assert-True ($null -eq (Test-LoopbackProxyUrl 'socks5://127.0.0.1:1080')) 'HTTP 代理层只接受 http/混合端口'
        Assert-True ($null -eq (Test-LoopbackProxyUrl '')) '空地址应返回 null'
    }

    Test-Case '解析 Clash 配置中的端口与控制器' {
        $yaml = @'
mixed-port: 7897
socks-port: 7898
port: 7899
external-controller: 127.0.0.1:9097
external-controller-pipe: \\.\pipe\verge-mihomo
secret: set-your-secret
'@
        $config = ConvertFrom-ClashConfigText -Text $yaml
        Assert-Equal $config.MixedPort 7897
        Assert-Equal $config.SocksPort 7898
        Assert-Equal $config.HttpPort 7899
        Assert-Equal $config.Controller '127.0.0.1:9097'
        Assert-Equal $config.Pipe '\\.\pipe\verge-mihomo'
        Assert-Equal $config.Secret 'set-your-secret'
        $empty = ConvertFrom-ClashConfigText -Text "mixed-port: 0`nexternal-controller: ''"
        Assert-Equal $empty.MixedPort 0
        Assert-Equal $empty.Controller ''
    }

    Test-Case '解析出口 IP 与地区并判断地区匹配' {
        $who = '{"ip":"1.2.3.4","success":true,"country_code":"US","region":"California","city":"Los Angeles","timezone":{"id":"America/Los_Angeles"}}'
        $geo = ConvertFrom-FailoverGeoJson -Raw $who -Source 'ipwho'
        Assert-Equal $geo.Country 'US'
        Assert-Equal $geo.Region 'California'
        Assert-Equal $geo.Timezone 'America/Los_Angeles'
        $info = '{"ip":"5.6.7.8","country":"HK","region":"Hong Kong","city":"Hong Kong","timezone":"Asia/Hong_Kong"}'
        $hk = ConvertFrom-FailoverGeoJson -Raw $info -Source 'ipinfo'
        Assert-Equal $hk.Country 'HK'
        Assert-True ($null -eq (ConvertFrom-FailoverGeoJson -Raw '{"success":false}' -Source 'ipwho')) '失败响应应为 null'
        Assert-True ($null -eq (ConvertFrom-FailoverGeoJson -Raw 'not json' -Source 'ipinfo')) '非法 JSON 应为 null'

        $policy = Get-FailoverRegionPolicy -TrustedRegions @('California')
        Assert-True (Test-FailoverRegionMatch -Geo $geo -Policy $policy) '美国加州应匹配'
        Assert-True (-not (Test-FailoverRegionMatch -Geo $hk -Policy $policy)) '香港不应匹配'
        $texas = [pscustomobject]@{ Country = 'US'; Region = 'Texas'; Timezone = 'America/Chicago' }
        Assert-True (-not (Test-FailoverRegionMatch -Geo $texas -Policy $policy)) '美国德州不应匹配'
        $tzPolicy = [pscustomobject]@{ Country = 'US'; Regions = @(); Timezone = 'America/Los_Angeles' }
        Assert-True (Test-FailoverRegionMatch -Geo $geo -Policy $tzPolicy) '无地区名单时应按预期时区兜底匹配'
    }

    Test-Case '候选代理选择：地区优先、当前粘滞、可配置兜底' {
        $settings = [pscustomobject]@{ RequireRegionMatch = $true; AllowRegionMismatch = $false; PreferTools = @('Veee', 'Clash Verge') }
        $veee = [pscustomobject]@{ Url = 'http://127.0.0.1:15236'; Tool = 'Veee'; Reachable = $true; RegionMatch = $true; LatencyMs = 300 }
        $clash = [pscustomobject]@{ Url = 'http://127.0.0.1:7897'; Tool = 'Clash Verge'; Reachable = $true; RegionMatch = $true; LatencyMs = 100 }
        $hk = [pscustomobject]@{ Url = 'http://127.0.0.1:7999'; Tool = 'Clash Verge'; Reachable = $true; RegionMatch = $false; LatencyMs = 50 }
        $dead = [pscustomobject]@{ Url = 'http://127.0.0.1:1080'; Tool = 'Shadowsocks'; Reachable = $false; RegionMatch = $false; LatencyMs = 0 }
        Assert-Equal (Select-FailoverCandidate -Probed @($hk, $dead, $clash, $veee) -Settings $settings).Tool 'Veee'
        Assert-Equal (Select-FailoverCandidate -Probed @($hk, $dead, $clash, $veee) -Settings $settings -ActiveUrl $clash.Url).Url $clash.Url
        Assert-Equal (Select-FailoverCandidate -Probed @($hk, $dead) -Settings $settings -ActiveUrl $veee.Url) $null
        $allow = [pscustomobject]@{ RequireRegionMatch = $true; AllowRegionMismatch = $true; PreferTools = @('Veee') }
        Assert-Equal (Select-FailoverCandidate -Probed @($hk, $dead) -Settings $allow).Url $hk.Url
        $noRegion = [pscustomobject]@{ RequireRegionMatch = $false; AllowRegionMismatch = $false; PreferTools = @('Veee') }
        Assert-Equal (Select-FailoverCandidate -Probed @($hk) -Settings $noRegion).Url $hk.Url
    }

    Test-Case 'Clash 代理组只挑选地区匹配的节点' {
        $json = @'
{
  "proxies": {
    "Proxy": { "type": "Selector", "now": "AutoSelect", "all": ["AutoSelect", "洛杉磯-2线 | 专线", "尊-香港-1线 | 专线"] },
    "AutoSelect": { "type": "URLTest", "now": "尊-香港-1线 | 专线", "all": ["洛杉磯-2线 | 专线", "尊-香港-1线 | 专线"] },
    "洛杉磯-2线 | 专线": { "type": "Vless", "alive": true },
    "尊-香港-1线 | 专线": { "type": "Vless", "alive": true }
  }
}
'@
        $proxies = ($json | ConvertFrom-Json).proxies
        $settings = [pscustomobject]@{ ClashRegionNodePattern = '洛杉磯|洛杉矶|Los Angeles|California|加州|美国|美國|\bUS\b|United States' }
        $nodes = @(Get-ClashRescueCandidates -Proxies $proxies -GroupName 'Proxy' -Settings $settings)
        Assert-Equal $nodes.Count 1
        Assert-Equal $nodes[0] '洛杉磯-2线 | 专线'
        $hkSettings = [pscustomobject]@{ ClashRegionNodePattern = '香港|Hong Kong' }
        $hkNodes = @(Get-ClashRescueCandidates -Proxies $proxies -GroupName 'Proxy' -Settings $hkSettings)
        Assert-Equal $hkNodes.Count 1
        Assert-Equal $hkNodes[0] '尊-香港-1线 | 专线'
    }

    Test-Case 'Clash 命名管道分块响应按字节解码' {
        $body = '{"name":"洛杉磯-2线","ok":true}'
        $bodyBytes = [Text.Encoding]::UTF8.GetBytes($body)
        $chunk = [Text.Encoding]::ASCII.GetBytes(("{0}`r`n" -f $bodyBytes.Length.ToString('x'))) + $bodyBytes + [Text.Encoding]::ASCII.GetBytes("`r`n0`r`n`r`n")
        $decoded = [Text.Encoding]::UTF8.GetString((ConvertFrom-ChunkedHttpBytes -Bytes $chunk))
        Assert-Equal $decoded $body
    }

    Write-Host ''
    Write-Host '== 断线自动切断 ==' -ForegroundColor Cyan

    Test-Case '配置包含断线守护默认项' {
        Assert-True ($null -ne $script:Config.connectionGuard) '缺少 connectionGuard 配置'
        Assert-True ([bool]$script:Config.connectionGuard.enabled) '断线守护未启用'
        Assert-True ([int]$script:Config.connectionGuard.tcpFailureThreshold -ge 2) 'TCP 失败阈值过松'
        Assert-True ([int]$script:Config.connectionGuard.probeIntervalMs -ge 500) '真实探测间隔过短'
        $settings = Get-ConnectionGuardSettings
        Assert-True ([bool]$settings.Enabled) 'Get-ConnectionGuardSettings 未读取启用状态'
        Assert-True ([int]$settings.TcpTimeoutMs -gt 0) '缺少 TCP 超时设置'
        Assert-True ([int]$settings.ProbeConnectTimeoutMs -ge 5000) 'HTTPS 探测连接超时过短，慢代理会被误判'
    }

    Test-Case '从桌面应用启动参数解析 proxy-server' {
        Assert-Equal (Get-ProxyServerFromCommandLine '"C:\app\ChatGPT.exe" --proxy-server=http://127.0.0.1:15236 --proxy-bypass-list="x;y"') 'http://127.0.0.1:15236'
        Assert-Equal (Get-ProxyServerFromCommandLine '--proxy-server="http://127.0.0.1:7897" --lang=en') 'http://127.0.0.1:7897'
        Assert-Equal (Get-ProxyServerFromCommandLine '--proxy-server=''http://127.0.0.1:7899''') 'http://127.0.0.1:7899'
        Assert-Equal (Get-ProxyServerFromCommandLine '--type=renderer --lang=en') ''
        Assert-Equal (Get-ProxyServerFromCommandLine '') ''
    }

    Test-Case '受保护应用代理决策：显式代理、系统代理与直连兜底' {
        $explicit = Resolve-ProtectedAppProxy -StateMode 'proxy' -ActiveUrl 'http://127.0.0.1:7897' -CommandLines @('ChatGPT.exe --proxy-server=http://127.0.0.1:15236')
        Assert-True $explicit.Protected '显式代理应用应受保护'
        Assert-Equal $explicit.ProxyUrl 'http://127.0.0.1:15236'
        Assert-Equal $explicit.Reason 'explicit'

        $system = Resolve-ProtectedAppProxy -StateMode 'proxy' -ActiveUrl 'http://127.0.0.1:7897' -CommandLines @('ChatGPT.exe --type=renderer')
        Assert-True $system.Protected '无显式代理时由系统代理保护'
        Assert-Equal $system.ProxyUrl 'http://127.0.0.1:7897'
        Assert-Equal $system.Reason 'system'

        $direct = Resolve-ProtectedAppProxy -StateMode 'direct' -ActiveUrl '' -CommandLines @('ChatGPT.exe --proxy-server=http://127.0.0.1:15236')
        Assert-True (-not $direct.Protected) '直连兜底状态下应切断桌面应用'
        Assert-Equal $direct.Reason 'direct-mode'

        $none = Resolve-ProtectedAppProxy -StateMode 'proxy' -ActiveUrl '' -CommandLines @('Claude.exe')
        Assert-True (-not $none.Protected) '没有任何代理时不应让应用运行'
        Assert-Equal $none.Reason 'no-active-proxy'
    }

    Test-Case '快速 TCP 探测能区分不可用端口' {
        Assert-True (-not (Test-ProxyTcpFast -Url 'http://127.0.0.1:1' -TimeoutMs 200)) '1 端口不应可达'
        Assert-True (-not (Test-ProxyTcpFast -Url 'not-a-url' -TimeoutMs 200)) '非法地址应返回 false'
    }

    Write-Host ''
    Write-Host '== 脚本与界面静态检查 ==' -ForegroundColor Cyan

    Test-Case '所有 PowerShell 脚本语法解析通过' {
        $files = @(Get-ChildItem -Path $Root -Recurse -Filter '*.ps1' | Where-Object { $_.FullName -notmatch '\\\.git\\' })
        Assert-True ($files.Count -ge 4) '未找到脚本文件'
        foreach ($file in $files) {
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors)
            Assert-Equal @($errors).Count 0 "$($file.Name) 存在语法错误：$($errors | Select-Object -First 1)"
        }
    }

    Test-Case '需要中文的脚本保留 UTF-8 BOM' {
        foreach ($relative in @('launcher.ps1', 'app\GuardApp.ps1', 'modules\GitHub.ps1', 'modules\FailoverRelay.ps1', 'modules\ProxyFailover.ps1', 'modules\ConnectionGuard.ps1', 'tests\run-tests.ps1')) {
            $path = Join-Path $Root $relative
            $bytes = [IO.File]::ReadAllBytes($path)
            $bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
            Assert-True $bom "$relative 缺少 UTF-8 BOM"
        }
    }

    Test-Case 'ui.xaml 是合法 XML 且元素名称与 GuardApp 清单一致' {
        $xamlText = [IO.File]::ReadAllText($XamlPath, [Text.Encoding]::UTF8)
        $doc = New-Object System.Xml.XmlDocument
        $doc.LoadXml($xamlText)
        $ns = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
        $ns.AddNamespace('x', 'http://schemas.microsoft.com/winfx/2006/xaml')
        $xamlNames = @($doc.SelectNodes('//*[@x:Name]', $ns) | ForEach-Object { $_.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml') })
        $appText = [IO.File]::ReadAllText($AppPath, [Text.Encoding]::UTF8)
        $match = [regex]::Match($appText, '(?s)\$names\s*=\s*@\((?<body>.*?)\r?\n\)')
        Assert-True $match.Success '未找到 GuardApp 的 $names 清单'
        $declared = @([regex]::Matches($match.Groups['body'].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        Assert-True ($declared.Count -gt 50) '元素清单解析异常'
        $declaredDuplicates = @($declared | Group-Object | Where-Object Count -gt 1 | ForEach-Object Name)
        Assert-Equal $declaredDuplicates.Count 0 "GuardApp 清单存在重复名称：$($declaredDuplicates -join ', ')"
        $missing = @($declared | Where-Object { $xamlNames -notcontains $_ })
        Assert-Equal $missing.Count 0 "XAML 缺少元素：$($missing -join ', ')"
    }

    Test-Case '弹窗与 Toast 覆盖整个窗口（回归：标题栏裁切）' {
        $xamlText = [IO.File]::ReadAllText($XamlPath, [Text.Encoding]::UTF8)
        $doc = New-Object System.Xml.XmlDocument
        $doc.LoadXml($xamlText)
        $ns = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
        $ns.AddNamespace('x', 'http://schemas.microsoft.com/winfx/2006/xaml')
        foreach ($name in @('Overlay', 'Toast')) {
            $node = $doc.SelectSingleNode("//*[@x:Name='$name']", $ns)
            Assert-True ($null -ne $node) "缺少元素 $name"
            Assert-Equal $node.GetAttribute('Grid.RowSpan') '2' "$name 必须跨两行显示"
        }
    }

    Test-Case '启动器秒开：先显示状态快照并静默后台刷新' {
        $appText = [IO.File]::ReadAllText($AppPath, [Text.Encoding]::UTF8)
        $launcherText = [IO.File]::ReadAllText((Join-Path $Root 'launcher.ps1'), [Text.Encoding]::UTF8)
        Assert-True ($appText.Contains('Load-StatusSnapshot')) 'GuardApp 缺少上次状态快照读取'
        Assert-True ($appText.Contains('Apply-Status $snapshot')) 'GuardApp 启动时未立即应用快照'
        Assert-True ($appText.Contains('Start-StatusRefresh 45 -Quiet')) 'GuardApp 缺少首次静默后台刷新'
        Assert-True ($appText.Contains('Stop-QuietJob')) 'GuardApp 缺少取消后台刷新任务的逻辑'
        Assert-True ($launcherText.Contains('last-status.json')) 'launcher 未写出状态快照'
        Assert-True ($launcherText.Contains('Invoke-CurlBatch')) 'launcher 缺少并行探测'
        Assert-True ($launcherText.Contains('--ssl-no-revoke')) 'curl 未禁用吊销检查以兼容系统证书状态'
        Assert-True ($launcherText.Contains('Get-TimestampAgeSeconds')) 'launcher 缺少缓存年龄判断'
        Assert-True ($launcherText.Contains('Invoke-ProxyFailover')) 'launcher 缺少代理自动容错'
        Assert-True ($launcherText.Contains('Invoke-ConnectionGuard')) 'launcher 缺少断线自动切断'
        Assert-True ($appText.Contains('-EnsureProxy')) 'GuardApp 状态刷新未触发代理容错'
        Assert-True ($appText.Contains('KillSwitchStatus')) 'GuardApp 未展示断线自动切断状态'
    }

    Test-Case '代理容错与固定端口转发随登录自启，不依赖主界面' {
        $proxyText = [IO.File]::ReadAllText((Join-Path $Root 'modules\ProxyFailover.ps1'), [Text.Encoding]::UTF8)
        $guardText = [IO.File]::ReadAllText((Join-Path $Root 'modules\ConnectionGuard.ps1'), [Text.Encoding]::UTF8)
        $launcherText = [IO.File]::ReadAllText((Join-Path $Root 'launcher.ps1'), [Text.Encoding]::UTF8)
        $relayText = [IO.File]::ReadAllText((Join-Path $Root 'modules\FailoverRelay.ps1'), [Text.Encoding]::UTF8)
        foreach ($token in @('AI-Desktop-Guard-Relay', 'AI-Desktop-Guard-ProxyStartup', 'start-relay.vbs', 'start-proxy-ensure.vbs', 'Ensure-FailoverRelay')) {
            Assert-True ($proxyText.Contains($token)) "ProxyFailover 缺少登录自启/转发接线：$token"
        }
        Assert-True ($launcherText.Contains("'relay'")) 'launcher 缺少 relay 动作'
        Assert-True ($launcherText.Contains('FailoverRelay.ps1')) 'launcher 未加载 FailoverRelay.ps1'
        Assert-True ($guardText.Contains('Ensure-FailoverRelay')) '断线守护未在启动时拉起固定端口转发'
        Assert-True ($guardText.Contains('Start-ConnectionGuardFailover')) '断线守护未在启动时触发代理巡检'
        Assert-True ($relayText.Contains('Local\AI-Desktop-Guard-FailoverRelay')) '转发器缺少单实例互斥锁'
        Assert-True ($relayText.Contains('_upstreamBlockedUntilTicks')) '转发器缺少上游失效后的快速回落'
        Assert-True (Test-Path (Join-Path $Root 'bin\start-relay.vbs')) '缺少 start-relay.vbs'
        Assert-True (Test-Path (Join-Path $Root 'bin\start-proxy-ensure.vbs')) '缺少 start-proxy-ensure.vbs'
    }

    Test-Case '最小化收起到系统托盘，不常驻任务栏' {
        $appText = [IO.File]::ReadAllText($AppPath, [Text.Encoding]::UTF8)
        foreach ($token in @('System.Windows.Forms.NotifyIcon', 'System.Windows.Forms.ContextMenuStrip', 'Hide-To-Tray', 'Show-GuardWindow', 'GuardWindowNative', 'Add_StateChanged', 'Add_Closed', 'Add_MouseClick', '$ui.BtnMin.Add_Click({ Hide-To-Tray })')) {
            Assert-True ($appText.Contains($token)) "GuardApp 缺少托盘逻辑：$token"
        }
        Assert-True ($appText.Contains('ShowBalloonTip')) 'GuardApp 最小化到托盘时未提示用户'
    }

    Test-Case '关闭按钮先确认：默认最小化到托盘，也可退出程序' {
        $appText = [IO.File]::ReadAllText($AppPath, [Text.Encoding]::UTF8)
        foreach ($token in @('Show-CloseConfirm', 'CancelText', 'OnCancel', '$win.Add_Closing', '最小化到托盘', '退出程序', 'Close-GuardWindow')) {
            Assert-True ($appText.Contains($token)) "GuardApp 缺少关闭确认逻辑：$token"
        }
        Assert-True ($appText.Contains('-OnOk { Hide-To-Tray }')) '关闭确认的默认操作应为最小化到托盘'
    }

    Test-Case '弹窗按钮随文案自适应宽度，避免文字超框' {
        $xamlText = [IO.File]::ReadAllText($XamlPath, [Text.Encoding]::UTF8)
        Assert-True ($xamlText -match '<Button x:Name="BtnOverlayOk"[^>]*MinWidth="108"') 'BtnOverlayOk 应使用 MinWidth 自适应宽度'
        Assert-True ($xamlText -match '<Button x:Name="BtnOverlayCancel"[^>]*MinWidth="92"') 'BtnOverlayCancel 应使用 MinWidth 自适应宽度'
        Assert-True ($xamlText -notmatch '<Button x:Name="BtnOverlayOk"[^>]*Width="108"') 'BtnOverlayOk 不应再固定 Width'
        Assert-True ($xamlText -notmatch '<Button x:Name="BtnOverlayCancel"[^>]*Width="92"') 'BtnOverlayCancel 不应再固定 Width'
        Assert-True ($xamlText -match '<Border Width="480"') '弹窗容器宽度应放宽到 480'
    }

    Test-Case '单实例运行：重复启动只唤回已运行窗口' {
        $appText = [IO.File]::ReadAllText($AppPath, [Text.Encoding]::UTF8)
        foreach ($token in @('Local\AI-Desktop-Guard-GuardApp', 'Local\AI-Desktop-Guard-GuardApp-Show', 'WaitOne(0)', 'AbandonedMutexException', 'OpenExisting', 'EventWaitHandle', 'single-instance: existing window signaled', 'single-instance: wake existing window', 'exit 0')) {
            Assert-True ($appText.Contains($token)) "GuardApp 缺少单实例逻辑：$token"
        }
    }

    Test-Case 'WPF 能正常加载 ui.xaml' {
        Add-Type -AssemblyName PresentationFramework
        Add-Type -AssemblyName PresentationCore
        Add-Type -AssemblyName WindowsBase
        Add-Type -AssemblyName System.Xaml
        $xamlText = [IO.File]::ReadAllText($XamlPath, [Text.Encoding]::UTF8)
        $reader = [System.Xml.XmlReader]::Create((New-Object System.IO.StringReader($xamlText)))
        $window = [System.Windows.Markup.XamlReader]::Load($reader)
        Assert-True ($null -ne $window) 'XAML 加载结果为空'
        foreach ($name in @('Overlay', 'Toast', 'BtnGithubOptimize', 'BtnGithubHome', 'PageHome')) {
            Assert-True ($null -ne $window.FindName($name)) "WPF 加载后找不到 $name"
        }
    }
}
finally {
    if (Test-Path $TempRoot) { Remove-Item $TempRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host ("结果：通过 {0} · 失败 {1} · 跳过 {2}" -f $script:Passed, $script:Failed, $script:Skipped) -ForegroundColor $(if ($script:Failed -eq 0) { 'Green' } else { 'Red' })
if ($script:Failed -gt 0) {
    Write-Host '失败项：' -ForegroundColor Red
    foreach ($item in $script:Failures) { Write-Host ("  - {0}" -f $item) -ForegroundColor Red }
    exit 1
}
exit 0
