#requires -Version 5.1
param(
    [string]$CaptureTo = '',
    [string]$StartPage = 'home',
    [switch]$SyncStatus
)

$ErrorActionPreference = 'Stop'

function Trace([string]$m) {
    if (-not $env:AIGUARD_TRACE) { return }
    try {
        $p = Join-Path $env:TEMP 'aiguard-trace.log'
        [IO.File]::AppendAllText($p, ("{0}  {1}`r`n" -f (Get-Date).ToString('HH:mm:ss.fff'), $m), (New-Object Text.UTF8Encoding $false))
    } catch { }
}

Trace 'boot'

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Xaml

try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

$AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RootDir = Split-Path -Parent $AppDir
$Launcher = Join-Path $RootDir 'launcher.ps1'
$ConfigPath = Join-Path $RootDir 'config.json'
$LogPath = Join-Path $RootDir 'logs\guard.jsonl'
$IconPath = Join-Path $AppDir 'aiguard.ico'
$XamlPath = Join-Path $AppDir 'ui.xaml'

$script:Status = $null
$script:Job = $null
$script:OverlayOk = $null
$script:ToastTimer = $null
$script:PageTransforms = @{}
$script:Busy = $false

# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------

function Br([string]$hex) {
    return (New-Object System.Windows.Media.BrushConverter).ConvertFromString($hex)
}

function Set-Text($element, [string]$text) {
    if ($null -eq $element) { return }
    if ($element -is [System.Windows.Controls.TextBlock]) {
        $element.Text = $text
    } elseif ($element -is [System.Windows.Controls.ContentControl]) {
        $element.Content = $text
    } else {
        try { $element.Text = $text } catch { }
    }
}

function Set-Dot($element, [string]$hex) {
    if ($null -ne $element) { $element.Fill = (Br $hex) }
}

function Fade-In($element, [int]$ms = 200) {
    $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
    $anim.From = 0.0
    $anim.To = 1.0
    $anim.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds($ms)
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    $anim.EasingFunction = $ease
    $element.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $anim)
}

function Pump([int]$Ms) {
    $deadline = (Get-Date).AddMilliseconds($Ms)
    while ((Get-Date) -lt $deadline) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [System.Windows.Threading.DispatcherPriority]::Background,
            [action]{})
        Start-Sleep -Milliseconds 30
    }
}

# ---------------------------------------------------------------------------
# 图标绘制
# ---------------------------------------------------------------------------

function New-ClaudeMark([string]$color, [double]$thickness = 4.4) {
    $canvas = New-Object System.Windows.Controls.Canvas
    $canvas.Width = 100
    $canvas.Height = 100
    $brush = Br $color
    $lengths = @(34, 27, 34, 27, 34, 27, 34, 27, 34, 27, 34, 27)
    for ($i = 0; $i -lt 12; $i++) {
        $len = $lengths[$i]
        $rect = New-Object System.Windows.Shapes.Rectangle
        $rect.Width = $thickness
        $rect.Height = $len
        $rect.RadiusX = $thickness / 2
        $rect.RadiusY = $thickness / 2
        $rect.Fill = $brush
        [System.Windows.Controls.Canvas]::SetLeft($rect, 50 - ($thickness / 2))
        [System.Windows.Controls.Canvas]::SetTop($rect, 50 - $len)
        $rotate = New-Object System.Windows.Media.RotateTransform
        $rotate.Angle = $i * 30
        $rotate.CenterX = $thickness / 2
        $rotate.CenterY = $len
        $rect.RenderTransform = $rotate
        [void]$canvas.Children.Add($rect)
    }
    return $canvas
}

function New-CodexMark([string]$color, [double]$thickness = 5.5, [switch]$NoBox) {
    $canvas = New-Object System.Windows.Controls.Canvas
    $canvas.Width = 100
    $canvas.Height = 100
    $brush = Br $color

    if (-not $NoBox) {
        $box = New-Object System.Windows.Shapes.Rectangle
        $box.Width = 78
        $box.Height = 78
        $box.RadiusX = 24
        $box.RadiusY = 24
        $box.Stroke = $brush
        $box.StrokeThickness = $thickness
        [System.Windows.Controls.Canvas]::SetLeft($box, 11)
        [System.Windows.Controls.Canvas]::SetTop($box, 11)
        [void]$canvas.Children.Add($box)
    }

    $chevron = New-Object System.Windows.Shapes.Path
    $figure = New-Object System.Windows.Media.PathFigure
    $figure.StartPoint = New-Object System.Windows.Point(22, 28)
    $s1 = New-Object System.Windows.Media.LineSegment
    $s1.Point = New-Object System.Windows.Point(44, 50)
    $s2 = New-Object System.Windows.Media.LineSegment
    $s2.Point = New-Object System.Windows.Point(22, 72)
    [void]$figure.Segments.Add($s1)
    [void]$figure.Segments.Add($s2)
    $geo = New-Object System.Windows.Media.PathGeometry
    [void]$geo.Figures.Add($figure)
    $chevron.Data = $geo
    $chevron.Stroke = $brush
    $chevron.StrokeThickness = $thickness
    $chevron.StrokeStartLineCap = [System.Windows.Media.PenLineCap]::Round
    $chevron.StrokeEndLineCap = [System.Windows.Media.PenLineCap]::Round
    $chevron.StrokeLineJoin = [System.Windows.Media.PenLineJoin]::Round
    [void]$canvas.Children.Add($chevron)

    $line = New-Object System.Windows.Shapes.Path
    $lf = New-Object System.Windows.Media.PathFigure
    $lf.StartPoint = New-Object System.Windows.Point(56, 72)
    $ls = New-Object System.Windows.Media.LineSegment
    $ls.Point = New-Object System.Windows.Point(78, 72)
    [void]$lf.Segments.Add($ls)
    $lgeo = New-Object System.Windows.Media.PathGeometry
    [void]$lgeo.Figures.Add($lf)
    $line.Data = $lgeo
    $line.Stroke = $brush
    $line.StrokeThickness = $thickness
    $line.StrokeStartLineCap = [System.Windows.Media.PenLineCap]::Round
    $line.StrokeEndLineCap = [System.Windows.Media.PenLineCap]::Round
    [void]$canvas.Children.Add($line)

    return $canvas
}

# ---------------------------------------------------------------------------
# 载入界面
# ---------------------------------------------------------------------------

$reader = New-Object System.IO.StreamReader($XamlPath, [Text.Encoding]::UTF8)
$xamlText = $reader.ReadToEnd()
$reader.Close()
$xmlReader = [System.Xml.XmlReader]::Create((New-Object System.IO.StringReader($xamlText)))
$win = [System.Windows.Markup.XamlReader]::Load($xmlReader)
Trace 'xaml loaded'

[AppDomain]::CurrentDomain.add_UnhandledException({
    param($s, $e)
    Trace ('FATAL: ' + $e.ExceptionObject.ToString())
})
$win.Dispatcher.add_UnhandledException({
    param($s, $e)
    Trace ('DISPATCHER: ' + $e.Exception.ToString())
    $e.Handled = $true
})

$names = @(
    'WindowRoot', 'Shell', 'TitleBar', 'BtnMin', 'BtnClose', 'StatusPill', 'StatusDot', 'StatusPulse', 'StatusText',
    'NavHome', 'NavDoctor', 'NavShield', 'NavLog',
    'PageHome', 'PageDoctor', 'PageShield', 'PageLog',
    'Greeting', 'GreetingSub', 'BtnRefreshHome', 'LastScanText',
    'CardClaude', 'ShiftClaude', 'ClaudeMarkBig', 'ClaudeMarkChip', 'ClaudeVersion', 'ClaudeDot', 'ClaudeStatus', 'ClaudeHint', 'BtnClaude', 'ClaudeBadge',
    'CardCodex', 'ShiftCodex', 'CodexMarkBig', 'CodexMarkChip', 'CodexVersion', 'CodexDot', 'CodexStatus', 'CodexHint', 'BtnCodex', 'CodexBadge',
    'EnvMeta', 'EnvTiles',
    'BtnDoctor', 'BtnAlign', 'BtnLock', 'BtnTrust', 'BtnRestore', 'BtnLogs',
    'DoctorSub', 'DoctorUpdated', 'BtnDoctorPage', 'DoctorClaudeMeta', 'DoctorCodexMeta', 'DoctorClaudeList', 'DoctorCodexList',
    'LockBadge', 'LockBadgeText', 'LockDesc', 'BtnLockInstall', 'BtnLockRemove',
    'SysTz', 'SysCulture', 'SysGeo', 'BtnAlign2', 'BtnRestore2',
    'TrustedClaude', 'TrustedCodex', 'BtnTrust2',
    'ProxyUrl', 'BtnOpenConfig', 'BtnOpenFolder',
    'BtnRefreshLogs', 'BtnOpenLogDir', 'LogList',
    'Overlay', 'OverlayIcon', 'OverlayTitle', 'OverlayMessage', 'BtnOverlayCancel', 'BtnOverlayOk',
    'Toast', 'ToastDot', 'ToastText'
)

$ui = @{}
foreach ($n in $names) {
    $el = $win.FindName($n)
    if ($null -eq $el) { throw "界面元素缺失：$n" }
    $ui[$n] = $el
}

if (Test-Path $IconPath) {
    try { $win.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([Uri]$IconPath) } catch { }
}
Trace 'names resolved'

[void]$ui.ClaudeMarkBig.Children.Add((New-ClaudeMark '#FFFFFF' 3.4))
[void]$ui.ClaudeMarkChip.Children.Add((New-ClaudeMark '#FFD9C9' 4.2))
[void]$ui.CodexMarkBig.Children.Add((New-CodexMark '#FFFFFF' 5.0))
[void]$ui.CodexMarkChip.Children.Add((New-CodexMark '#B7F5E2' 7.0 -NoBox))

# ---------------------------------------------------------------------------
# 窗口尺寸与拖动
# ---------------------------------------------------------------------------

try {
    $area = [System.Windows.SystemParameters]::WorkArea
    $maxW = $area.Width * 0.94
    $maxH = $area.Height * 0.94
    if ($win.Width -gt $maxW) { $win.Width = [math]::Round($maxW) }
    if ($win.Height -gt $maxH) { $win.Height = [math]::Round($maxH) }
} catch { }

$ui.TitleBar.Add_MouseLeftButtonDown({
    try { $win.DragMove() } catch { }
})
$ui.BtnMin.Add_Click({ $win.WindowState = 'Minimized' })
$ui.BtnClose.Add_Click({
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fade.To = 0
    $fade.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds(120)
    $win.BeginAnimation([System.Windows.Window]::OpacityProperty, $fade)
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(140)
    $timer.Add_Tick({
        $timer.Stop()
        $win.Close()
    })
    $timer.Start()
})

# ---------------------------------------------------------------------------
# 卡片悬停
# ---------------------------------------------------------------------------

function Add-CardHover($card, $shift, [string]$accent) {
    $card.Add_MouseEnter({
        $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
        $anim.To = -5
        $anim.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds(170)
        $ease = New-Object System.Windows.Media.Animation.CubicEase
        $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
        $anim.EasingFunction = $ease
        $shift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $anim)
        $card.BorderBrush = Br $accent
    })
    $card.Add_MouseLeave({
        $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
        $anim.To = 0
        $anim.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds(210)
        $ease = New-Object System.Windows.Media.Animation.CubicEase
        $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
        $anim.EasingFunction = $ease
        $shift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $anim)
        $card.BorderBrush = Br '#22FFFFFF'
    })
}

Add-CardHover $ui.CardClaude $ui.ShiftClaude '#55E8896A'
Add-CardHover $ui.CardCodex $ui.ShiftCodex '#556EE7C0'

# ---------------------------------------------------------------------------
# 提示与遮罩
# ---------------------------------------------------------------------------

function Hide-Toast {
    if ($script:ToastTimer) { $script:ToastTimer.Stop() }
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fade.To = 0
    $fade.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds(160)
    $ui.Toast.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
    $script:ToastTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:ToastTimer.Interval = [TimeSpan]::FromMilliseconds(170)
    $script:ToastTimer.Add_Tick({
        $script:ToastTimer.Stop()
        $ui.Toast.Visibility = 'Collapsed'
    })
    $script:ToastTimer.Start()
}

function Show-Toast([string]$text, [string]$kind = 'ok') {
    $color = switch ($kind) {
        'ok' { '#5EEAD4' }
        'warn' { '#FBBF24' }
        'fail' { '#FB7185' }
        default { '#93A5FF' }
    }
    if ($script:ToastTimer) { $script:ToastTimer.Stop() }
    Set-Dot $ui.ToastDot $color
    Set-Text $ui.ToastText $text
    $ui.Toast.Visibility = 'Visible'
    $ui.Toast.Opacity = 1
    Fade-In $ui.Toast 180
    $script:ToastTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:ToastTimer.Interval = [TimeSpan]::FromSeconds(3.2)
    $script:ToastTimer.Add_Tick({
        $script:ToastTimer.Stop()
        Hide-Toast
    })
    $script:ToastTimer.Start()
}

function Hide-Overlay {
    $ui.Overlay.Visibility = 'Collapsed'
    $script:OverlayOk = $null
}

function Show-Message {
    param([string]$Title, [string]$Message, [string]$OkText = '知道了')
    $ui.OverlayIcon.Text = [char]0xE946
    Set-Text $ui.OverlayTitle $Title
    Set-Text $ui.OverlayMessage $Message
    $ui.BtnOverlayOk.Content = $OkText
    $ui.BtnOverlayCancel.Visibility = 'Collapsed'
    $script:OverlayOk = $null
    $ui.Overlay.Visibility = 'Visible'
}

function Show-Confirm {
    param([string]$Title, [string]$Message, [string]$OkText = '确定', [string]$CancelText = '取消', [scriptblock]$OnOk)
    $ui.OverlayIcon.Text = [char]0xE7BA
    Set-Text $ui.OverlayTitle $Title
    Set-Text $ui.OverlayMessage $Message
    $ui.BtnOverlayOk.Content = $OkText
    $ui.BtnOverlayCancel.Content = $CancelText
    $ui.BtnOverlayCancel.Visibility = 'Visible'
    $script:OverlayOk = $OnOk
    $ui.Overlay.Visibility = 'Visible'
    Fade-In $ui.Overlay 140
}

$ui.BtnOverlayCancel.Add_Click({
    $script:OverlayOk = $null
    Hide-Overlay
})

# ---------------------------------------------------------------------------
# 页面切换
# ---------------------------------------------------------------------------

$pages = @{
    'home'   = $ui.PageHome
    'doctor' = $ui.PageDoctor
    'shield' = $ui.PageShield
    'log'    = $ui.PageLog
}
$navs = @{
    'home'   = $ui.NavHome
    'doctor' = $ui.NavDoctor
    'shield' = $ui.NavShield
    'log'    = $ui.NavLog
}

function Show-Page([string]$name) {
    Trace ("show-page {0}" -f $name)
    foreach ($key in $pages.Keys) {
        Trace ('  vis ' + $key)
        if ($key -eq $name) {
            $pages[$key].Visibility = 'Visible'
        } else {
            $pages[$key].Visibility = 'Collapsed'
        }
    }
    Trace '  vis done'
    $navs[$name].IsChecked = $true
    Trace '  nav done'
    $page = $pages[$name]
    if (-not $script:PageTransforms.ContainsKey($name)) {
        $tt = New-Object System.Windows.Media.TranslateTransform
        $page.RenderTransform = $tt
        $script:PageTransforms[$name] = $tt
    }
    $tt = $script:PageTransforms[$name]
    $slide = New-Object System.Windows.Media.Animation.DoubleAnimation
    $slide.From = 10
    $slide.To = 0
    $slide.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds(220)
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    $slide.EasingFunction = $ease
    $tt.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $slide)
    Fade-In $page 220

    if ($name -eq 'log') { Refresh-Logs }
    if ($name -eq 'doctor' -and $script:Status) { Apply-Doctor $script:Status }
    if ($name -eq 'shield' -and $script:Status) { Apply-Shield $script:Status }
}

$ui.NavHome.Add_Checked({ Show-Page 'home' })
$ui.NavDoctor.Add_Checked({ Show-Page 'doctor' })
$ui.NavShield.Add_Checked({ Show-Page 'shield' })
$ui.NavLog.Add_Checked({ Show-Page 'log' })

# ---------------------------------------------------------------------------
# 状态渲染
# ---------------------------------------------------------------------------

$statusColor = @{
    'PASS' = '#5EEAD4'
    'WARN' = '#FBBF24'
    'FAIL' = '#FB7185'
    'INFO' = '#93A5FF'
}

function Check-Of($app, [string]$name) {
    if ($null -eq $app -or $null -eq $app.checks) { return $null }
    foreach ($c in $app.checks) { if ($c.name -eq $name) { return $c } }
    return $null
}

function Apply-Header($s) {
    $fail = [int]$s.health.fail
    $warn = [int]$s.health.warn
    $proxyOk = [bool]$s.proxy.ok

    if (-not $proxyOk) {
        Set-Dot $ui.StatusDot '#FB7185'
        Set-Text $ui.StatusText '代理未连接'
    } elseif ($fail -gt 0) {
        Set-Dot $ui.StatusDot '#FB7185'
        Set-Text $ui.StatusText ("环境异常 · {0} 项" -f $fail)
    } elseif ($warn -gt 0) {
        Set-Dot $ui.StatusDot '#FBBF24'
        Set-Text $ui.StatusText ("基本稳定 · {0} 项提醒" -f $warn)
    } else {
        Set-Dot $ui.StatusDot '#5EEAD4'
        Set-Text $ui.StatusText '环境稳定'
    }
    Set-Dot $ui.StatusPulse $ui.StatusDot.Fill.ToString()

    $ip = $s.ip
    $hour = (Get-Date).Hour
    $hello = if ($hour -lt 5) { '夜深了' } elseif ($hour -lt 11) { '早上好' } elseif ($hour -lt 18) { '下午好' } else { '晚上好' }
    $user = $env:USERNAME
    Set-Text $ui.Greeting ("{0}，{1}" -f $hello, $user)

    if (-not $proxyOk) {
        Set-Text $ui.GreetingSub '代理没有响应，先启动代理客户端，再点「重新检测」'
    } elseif ($fail -gt 0) {
        Set-Text $ui.GreetingSub ("有 {0} 项阻断，建议先看体检报告再启动" -f $fail)
    } elseif ($ip) {
        Set-Text $ui.GreetingSub ("环境已就绪 · 出口位于 {0}, {1} · 时区与系统一致" -f $ip.city, $ip.country)
    } else {
        Set-Text $ui.GreetingSub '环境已就绪'
    }

    try {
        $t = [datetime]::Parse($s.generatedAt)
        Set-Text $ui.LastScanText ("上次检测 {0}" -f $t.ToString('HH:mm:ss'))
    } catch { }
}

function Apply-Card([string]$key, $app) {
    $isClaude = $key -eq 'claude'
    $verEl = if ($isClaude) { $ui.ClaudeVersion } else { $ui.CodexVersion }
    $dotEl = if ($isClaude) { $ui.ClaudeDot } else { $ui.CodexDot }
    $statusEl = if ($isClaude) { $ui.ClaudeStatus } else { $ui.CodexStatus }
    $hintEl = if ($isClaude) { $ui.ClaudeHint } else { $ui.CodexHint }
    $badgeEl = if ($isClaude) { $ui.ClaudeBadge } else { $ui.CodexBadge }
    $btnEl = if ($isClaude) { $ui.BtnClaude } else { $ui.BtnCodex }

    if (-not $app.installed) {
        Set-Text $verEl '未安装'
        Set-Dot $dotEl '#FB7185'
        Set-Text $statusEl '找不到应用'
        Set-Text $hintEl ($app.error)
        $badgeEl.Visibility = 'Collapsed'
        $btnEl.IsEnabled = $false
        return
    }

    Set-Text $verEl ("v{0}" -f $app.version)
    $btnEl.IsEnabled = $true

    if ([int]$app.running -gt 0) {
        Set-Dot $dotEl '#5EEAD4'
        Set-Text $statusEl '正在运行'
        Set-Text $hintEl ("{0} 个进程 · 启动会先关闭旧实例" -f $app.running)
        $badgeEl.Visibility = 'Visible'
        $btnEl.Content = '重新启动'
    } elseif ([int]$app.failures -gt 0) {
        Set-Dot $dotEl '#FB7185'
        Set-Text $statusEl ("有 {0} 项阻断" -f $app.failures)
        Set-Text $hintEl '点击启动会显示具体原因'
        $badgeEl.Visibility = 'Collapsed'
        $btnEl.Content = '启 动'
    } else {
        Set-Dot $dotEl '#5EEAD4'
        Set-Text $statusEl '就绪'
        if ($app.warnings -gt 0) {
            Set-Text $hintEl ("{0} 项提醒 · 代理与隐私参数已注入" -f $app.warnings)
        } else {
            Set-Text $hintEl '代理与隐私参数已注入'
        }
        $badgeEl.Visibility = 'Collapsed'
        $btnEl.Content = '启 动'
    }
}

function Apply-Tiles($s) {
    $claude = $s.apps.claude
    $items = New-Object System.Collections.ArrayList

    $ipCheck = Check-Of $claude '出口 IP'
    $ipValue = if ($s.ip) { $s.ip.ip } else { '—' }
    $ipHint = if ($s.ip) { ("{0}, {1}" -f $s.ip.city, $s.ip.country) } else { '无法读取' }
    [void]$items.Add([pscustomobject]@{ Label = '出口 IP'; Value = $ipValue; Hint = $ipHint; Dot = $statusColor[$ipCheck.status] })

    $tzCheck = Check-Of $claude '系统时区'
    [void]$items.Add([pscustomobject]@{
            Label = '时区'
            Value = if ($s.system.timezone -eq $s.system.expectedTimezone) { 'US Pacific' } else { '不一致' }
            Hint  = $s.system.timezone
            Dot   = $statusColor[$tzCheck.status]
        })

    $culCheck = Check-Of $claude '系统区域'
    [void]$items.Add([pscustomobject]@{
            Label = '区域'
            Value = $s.system.culture
            Hint  = ("GeoId {0}" -f $s.system.geoId)
            Dot   = $statusColor[$culCheck.status]
        })

    $dnsCheck = Check-Of $claude 'DNS 出口'
    $dnsOrg = ''
    if ($s.dns -and $s.dns.geo -match ' - (.+)$') { $dnsOrg = $matches[1] }
    $dnsValue = if ($dnsOrg) { ($dnsOrg -replace ', Inc\.$', '') } elseif ($s.dns) { 'United States' } else { '—' }
    $dnsHint = if ($s.dns) { $s.dns.ip } else { '未返回结果' }
    [void]$items.Add([pscustomobject]@{ Label = 'DNS'; Value = $dnsValue; Hint = $dnsHint; Dot = $statusColor[$dnsCheck.status] })

    $skewCheck = Check-Of $claude '时钟偏差'
    $skewValue = if ($null -ne $s.skew) { ("{0} 秒" -f $s.skew) } else { '—' }
    [void]$items.Add([pscustomobject]@{ Label = '时钟偏差'; Value = $skewValue; Hint = '与网络时间对比'; Dot = $statusColor[$skewCheck.status] })

    $rules = [int]$s.firewall.rules
    [void]$items.Add([pscustomobject]@{
            Label = '网络锁'
            Value = if ($rules -gt 0) { '已启用' } else { '未启用' }
            Hint  = if ($rules -gt 0) { ("{0} 条规则" -f $rules) } else { '可选 · 严格模式' }
            Dot   = if ($rules -gt 0) { '#5EEAD4' } else { '#93A5FF' }
        })

    $ui.EnvTiles.ItemsSource = $items
    try {
        $t = [datetime]::Parse($s.generatedAt)
        Set-Text $ui.EnvMeta ("刷新于 {0}" -f $t.ToString('HH:mm:ss'))
    } catch { }
}

function Apply-Doctor($s) {
    foreach ($key in @('claude', 'codex')) {
        $app = $s.apps.$key
        $list = if ($key -eq 'claude') { $ui.DoctorClaudeList } else { $ui.DoctorCodexList }
        $meta = if ($key -eq 'claude') { $ui.DoctorClaudeMeta } else { $ui.DoctorCodexMeta }

        if (-not $app.installed) {
            $list.ItemsSource = @([pscustomobject]@{ Name = '未安装'; Detail = $app.error; Dot = '#FB7185' })
            Set-Text $meta '未安装'
            continue
        }

        $rows = New-Object System.Collections.ArrayList
        foreach ($c in $app.checks) {
            [void]$rows.Add([pscustomobject]@{
                    Name   = $c.name
                    Detail = $c.detail
                    Dot    = $statusColor[$c.status]
                })
        }
        $list.ItemsSource = $rows
        Set-Text $meta ("v{0} · 通过 {1} · 提醒 {2} · 阻断 {3}" -f $app.version,
            (@($app.checks | Where-Object { $_.status -eq 'PASS' }).Count),
            (@($app.checks | Where-Object { $_.status -eq 'WARN' }).Count),
            (@($app.checks | Where-Object { $_.status -eq 'FAIL' }).Count))
    }
    try {
        $t = [datetime]::Parse($s.generatedAt)
        Set-Text $ui.DoctorUpdated ("更新于 {0}" -f $t.ToString('HH:mm:ss'))
    } catch { }
}

function Apply-Shield($s) {
    $rules = [int]$s.firewall.rules
    if ($rules -gt 0) {
        Set-Text $ui.LockBadgeText ("已启用 · {0} 条" -f $rules)
        $ui.LockBadge.Background = Br '#1F5EEAD4'
        $ui.LockBadgeText.Foreground = Br '#9EE8D2'
        Set-Text $ui.LockDesc 'Claude 与 Codex 只能访问本机回环，直连 DNS、QUIC、遥测与自动更新均被阻断。'
        $ui.BtnLockInstall.Content = '重新应用'
    } else {
        Set-Text $ui.LockBadgeText '未启用'
        $ui.LockBadge.Background = Br '#14FFFFFF'
        $ui.LockBadgeText.Foreground = Br '#8A90B4'
        Set-Text $ui.LockDesc '只允许 Claude / Codex 访问本机回环，其余出站流量全部阻断。'
        $ui.BtnLockInstall.Content = '启用网络锁'
    }

    $tzOk = $s.system.timezone -eq $s.system.expectedTimezone
    Set-Text $ui.SysTz ("{0} · {1}" -f $s.system.timezone, $(if ($tzOk) { '已对齐' } else { '未对齐' }))
    $ui.SysTz.Foreground = Br $(if ($tzOk) { '#DCE0F2' } else { '#FBBF24' })
    $culOk = $s.system.culture -eq $s.system.expectedCulture
    Set-Text $ui.SysCulture ("{0} · {1}" -f $s.system.culture, $(if ($culOk) { '已对齐' } else { '未对齐' }))
    $ui.SysCulture.Foreground = Br $(if ($culOk) { '#DCE0F2' } else { '#FBBF24' })
    $geoOk = [int]$s.system.geoId -eq [int]$s.system.expectedGeoId
    Set-Text $ui.SysGeo ("{0} · {1}" -f $s.system.geoId, $(if ($geoOk) { '已对齐' } else { '未对齐' }))
    $ui.SysGeo.Foreground = Br $(if ($geoOk) { '#DCE0F2' } else { '#FBBF24' })

    Set-Text $ui.TrustedClaude $(if ($s.apps.claude.trustedIp) { $s.apps.claude.trustedIp } else { '未锁定' })
    Set-Text $ui.TrustedCodex $(if ($s.apps.codex.trustedIp) { $s.apps.codex.trustedIp } else { '未锁定' })
    Set-Text $ui.ProxyUrl $s.proxy.url

    $lockText = if ($rules -gt 0) { '关闭网络锁' } else { '网络锁' }
    Set-Text $ui.BtnLock $lockText
}

function Apply-Status($s) {
    $script:Status = $s
    Apply-Header $s
    Apply-Card 'claude' $s.apps.claude
    Apply-Card 'codex' $s.apps.codex
    Apply-Tiles $s
    Apply-Doctor $s
    Apply-Shield $s
}

# ---------------------------------------------------------------------------
# 后台任务
# ---------------------------------------------------------------------------

$script:Timer = New-Object System.Windows.Threading.DispatcherTimer
$script:Timer.Interval = [TimeSpan]::FromMilliseconds(220)

function Set-Busy([bool]$busy, [string]$text = '') {
    $script:Busy = $busy
    foreach ($b in @($ui.BtnClaude, $ui.BtnCodex, $ui.BtnDoctor, $ui.BtnDoctorPage, $ui.BtnRefreshHome,
            $ui.BtnAlign, $ui.BtnAlign2, $ui.BtnRestore, $ui.BtnRestore2, $ui.BtnTrust, $ui.BtnTrust2,
            $ui.BtnLock, $ui.BtnLockInstall, $ui.BtnLockRemove)) {
        $b.IsEnabled = -not $busy
    }
    if ($busy) {
        if ($text) { Set-Text $ui.StatusText $text }
        $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
        $anim.From = 0.85
        $anim.To = 0.0
        $anim.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds(900)
        $anim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        [System.Windows.Media.Animation.Storyboard]::SetTarget($anim, $ui.StatusPulse)
        [System.Windows.Media.Animation.Storyboard]::SetTargetProperty($anim, (New-Object System.Windows.PropertyPath('Opacity')))
        $sb = New-Object System.Windows.Media.Animation.Storyboard
        [void]$sb.Children.Add($anim)
        $sb.Begin()
    } else {
        $ui.StatusPulse.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
        $ui.StatusPulse.Opacity = 0.25
    }
}

function Start-Launcher {
    param([string]$ArgLine, [string]$Kind, [string]$App = '', [switch]$Elevated, [string]$StatusFile = '')

    if ($script:Job) { return $false }

    $full = '-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $Launcher, $ArgLine

    try {
        if ($Elevated) {
            $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $full -Verb RunAs -WindowStyle Hidden -PassThru
        } else {
            $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $full -WindowStyle Hidden -PassThru
        }
    } catch {
        Set-Busy $false
        Show-Toast ("无法启动检查进程：{0}" -f $_.Exception.Message) 'fail'
        return $false
    }

    $script:Job = [pscustomobject]@{
        Proc       = $p
        Kind       = $Kind
        App        = $App
        StatusFile = $StatusFile
        Elevated   = [bool]$Elevated
        Started    = Get-Date
    }
    return $true
}

function Get-LogTailText([int]$count = 4) {
    try {
        if (-not (Test-Path $LogPath)) { return '' }
        $lines = @([IO.File]::ReadAllLines($LogPath, [Text.Encoding]::UTF8) | Select-Object -Last $count)
        $out = @()
        foreach ($line in $lines) {
            try {
                $e = $line | ConvertFrom-Json
                $senior = if ($e.event) { $e.event } else { '?' }
                $parts = @()
                foreach ($k in @('app', 'ip', 'country', 'ok', 'error', 'failures')) {
                    if ($null -ne $e.$k) { $parts += ("{0}={1}" -f $k, $e.$k) }
                }
                $out += ("{0} {1}" -f $senior, ($parts -join ' '))
            } catch { }
        }
        return ($out -join "`n")
    } catch {
        return ''
    }
}

function Start-StatusRefresh([int]$MaxAge = 45) {
    if ($script:Job) { return }
    $file = Join-Path $env:TEMP ('aiguard-status-' + [guid]::NewGuid().ToString('N') + '.json')
    Set-Busy $true '正在检测环境…'
    $arg = '-Action status -StatusFile "{0}" -NonInteractive -MaxAge {1}' -f $file, $MaxAge
    if (-not (Start-Launcher -ArgLine $arg -Kind 'status' -StatusFile $file)) { return }
    $script:Job.StatusFile = $file
}

function Start-Launch([string]$key, [switch]$CloseRunning, [switch]$AcceptNewIp) {
    if ($script:Job) { return }
    $arg = '-Action launch -App {0} -NonInteractive' -f $key
    if ($CloseRunning) { $arg += ' -CloseRunning' }
    if ($AcceptNewIp) { $arg += ' -AcceptNewIp' }
    Set-Busy $true '正在启动…'
    [void](Start-Launcher -ArgLine $arg -Kind 'launch' -App $key)
}

function Start-Action([string]$action, [string]$label) {
    if ($script:Job) { return }
    $arg = '-Action {0} -NonInteractive -Force' -f $action
    Set-Busy $true $label
    [void](Start-Launcher -ArgLine $arg -Kind 'action' -App $action -Elevated)
}

function Complete-Job {
    $job = $script:Job
    if ($null -eq $job) { return }
    if (-not $job.Proc.HasExited) { return }
    $code = 0
    try { $code = $job.Proc.ExitCode } catch { $code = -1 }
    $tail = Get-LogTailText 5

    $script:Job = $null
    Set-Busy $false
    if ($script:Status) { Apply-Header $script:Status }

    switch ($job.Kind) {
        'status' {
            $ok = $false
            if ($job.StatusFile -and (Test-Path $job.StatusFile)) {
                try {
                    $s = [IO.File]::ReadAllText($job.StatusFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
                    Apply-Status $s
                    $ok = $true
                } catch { }
                try { Remove-Item $job.StatusFile -Force -ErrorAction SilentlyContinue } catch { }
            }
            if (-not $ok) {
                Show-Toast '读取环境状态失败' 'fail'
                Set-Text $ui.StatusText '检测失败'
            }
        }
        'launch' {
            if ($code -eq 0) {
                $name = if ($job.App -eq 'claude') { 'Claude' } else { 'Codex' }
                Show-Toast ("{0} 已启动，代理与隐私参数已生效" -f $name) 'ok'
                Start-StatusRefresh -MaxAge 600
            } else {
                $reason = switch ($code) {
                    2 { '体检没有通过，已按严格模式阻止启动。' }
                    3 { '需要你确认的项没有确认（出口 IP 变了，或应用还在运行）。' }
                    4 { '启动器没能把应用拉起来，请查看日志。' }
                    default { '启动器返回了异常状态。' }
                }
                Show-Message '启动被拦截' ("{0}`n`n点击「重新检测」可以看到当前实时状态。`n`n最近记录：`n{1}" -f $reason, $tail) '知道了'
            }
        }
        'action' {
            $labelMap = @{
                'align'       = '系统对齐'
                'restore'     = '恢复系统'
                'lock-install' = '网络锁'
                'lock-remove' = '移除网络锁'
                'trust-ip'    = '信任当前 IP'
            }
            $name = $labelMap[$job.App]
            if ($code -eq 0) {
                Show-Toast ("{0} 已完成" -f $name) 'ok'
                Start-StatusRefresh -MaxAge 0
            } else {
                Show-Message ("{0} 未完成" -f $name) ("返回代码 {0}。`n`n最近记录：`n{1}" -f $code, $tail) '知道了'
            }
        }
    }
}

$script:Timer.Add_Tick({
    if ($script:Job) { Complete-Job }
})
$script:Timer.Start()

# ---------------------------------------------------------------------------
# 日志
# ---------------------------------------------------------------------------

$eventNames = @{
    'launch-ok'          = '启动成功'
    'launch-blocked'     = '启动被拦截'
    'launch-failed'      = '启动失败'
    'launch-abort-ip'    = 'IP 变化中止'
    'launch-not-detected' = '未检测到窗口'
    'doctor'             = '环境体检'
    'align'              = '系统对齐'
    'restore'            = '恢复系统'
    'lock-install'       = '安装网络锁'
    'lock-remove'        = '移除网络锁'
    'trust-ip'           = '信任 IP'
    'activate'           = '激活应用'
    'fatal'              = '错误'
}

$logKeyNames = @{
    'app'      = '应用'
    'ip'       = 'IP'
    'timezone' = '时区'
    'country'  = '国家'
    'failures' = '失败项'
    'count'    = '数量'
    'version'  = '版本'
    'ok'       = '结果'
    'error'    = '错误'
}

function Format-LogDetail($entry) {
    $parts = @()
    foreach ($k in @('app', 'ip', 'timezone', 'country', 'failures', 'count', 'version', 'ok', 'error')) {
        $v = $entry.$k
        if ($null -eq $v -or "$v" -eq '') { continue }
        if ($v -is [array]) { $v = ($v -join ' / ') }
        if ($k -eq 'app') {
            if ($v -eq 'claude') { $v = 'Claude' } elseif ($v -eq 'codex') { $v = 'Codex' }
        }
        $label = if ($logKeyNames.ContainsKey($k)) { $logKeyNames[$k] } else { $k }
        $parts += ("{0} {1}" -f $label, $v)
    }
    return ($parts -join '   ·   ')
}

function Refresh-Logs {
    $rows = New-Object System.Collections.ArrayList
    if (Test-Path $LogPath) {
        try {
            $lines = [IO.File]::ReadAllLines($LogPath, [Text.Encoding]::UTF8)
            $take = @($lines | Select-Object -Last 120)
            [array]::Reverse($take)
            foreach ($line in $take) {
                if (-not $line.Trim()) { continue }
                try {
                    $e = $line | ConvertFrom-Json
                    $t = [datetime]::Parse($e.ts).ToString('MM-dd HH:mm:ss')
                    $ev = if ($eventNames.ContainsKey($e.event)) { $eventNames[$e.event] } else { $e.event }
                    $tone = switch -Wildcard ($e.event) {
                        'launch-ok' { '#9EE8D2' }
                        'launch-blocked' { '#FB7185' }
                        'launch-failed' { '#FB7185' }
                        'fatal' { '#FB7185' }
                        'lock-*' { '#C4B5FD' }
                        'align' { '#C4B5FD' }
                        'restore' { '#FBBF24' }
                        'trust-ip' { '#93A5FF' }
                        default { '#A8AECF' }
                    }
                    [void]$rows.Add([pscustomobject]@{
                            Time   = $t
                            Action = $ev
                            Detail = (Format-LogDetail $e)
                            Tone   = $tone
                        })
                } catch { }
            }
        } catch { }
    }
    if ($rows.Count -eq 0) {
        [void]$rows.Add([pscustomobject]@{ Time = ''; Action = '暂无记录'; Detail = '完成一次体检或启动后，这里会出现记录'; Tone = '#666C8E' })
    }
    $ui.LogList.ItemsSource = $rows
}

# ---------------------------------------------------------------------------
# 交互
# ---------------------------------------------------------------------------

function Invoke-LaunchFlow([string]$key) {
    if ($script:Job) { return }
    $s = $script:Status
    if (-not $s) { Show-Toast '还在读取环境状态，请稍候' 'warn'; return }

    $app = $s.apps.$key
    $name = if ($key -eq 'claude') { 'Claude' } else { 'Codex' }

    if (-not $app.installed) {
        Show-Message ("找不到 {0}" -f $name) '应用未安装或包信息读取失败，请确认 Microsoft Store 版本已安装。'
        return
    }

    if ([int]$app.failures -gt 0) {
        $lines = @($app.checks | Where-Object { $_.status -eq 'FAIL' } | ForEach-Object { "· {0}：{1}" -f $_.name, $_.detail })
        Show-Confirm -Title ("{0} 的体检未通过" -f $name) `
            -Message (("按严格模式，以下项目必须先处理：`n`n{0}`n`n处理完再点「一键体检」复查。" -f ($lines -join "`n"))) `
            -OkText '查看体检报告' `
            -OnOk { Show-Page 'doctor' }
        return
    }

    $needClose = [int]$app.running -gt 0
    $needTrust = [bool]$app.ipChanged

    if ($needClose -and $needTrust) {
        Show-Confirm -Title ("{0} 正在运行" -f $name) `
            -Message ("新启动不会把代理参数注入已运行的实例，需要先关闭。`n`n同时出口 IP 与上次记录不同：`n上次 {0} → 本次 {1}。`n同账号频繁换 IP 是主要封号风险。" -f $app.trustedIp, $s.ip.ip) `
            -OkText '关闭并启动' -OnOk ({ Start-Launch $key -CloseRunning -AcceptNewIp }.GetNewClosure())
        return
    }
    if ($needClose) {
        Show-Confirm -Title ("{0} 正在运行" -f $name) `
            -Message '新启动不会把代理参数注入已运行的实例。是否关闭当前实例并重新启动？' `
            -OkText '关闭并重启' -OnOk ({ Start-Launch $key -CloseRunning }.GetNewClosure())
        return
    }
    if ($needTrust) {
        Show-Confirm -Title '出口 IP 已变化' `
            -Message ("上次记录 {0}，本次 {1}（{2}, {3}）。`n`n如果这就是你的固定节点，可以信任并继续；否则先检查代理。" -f $app.trustedIp, $s.ip.ip, $s.ip.city, $s.ip.country) `
            -OkText '信任并启动' -OnOk ({ Start-Launch $key -AcceptNewIp }.GetNewClosure())
        return
    }

    Start-Launch $key
}

$ui.BtnClaude.Add_Click({ Invoke-LaunchFlow 'claude' })
$ui.BtnCodex.Add_Click({ Invoke-LaunchFlow 'codex' })

$ui.BtnRefreshHome.Add_Click({ Start-StatusRefresh -MaxAge 0 })
$ui.BtnDoctor.Add_Click({ Start-StatusRefresh -MaxAge 0 })
$ui.BtnDoctorPage.Add_Click({ Start-StatusRefresh -MaxAge 0 })
$ui.BtnRefreshLogs.Add_Click({ Refresh-Logs })

$ui.BtnAlign.Add_Click({
    Show-Confirm -Title '对齐系统设置' -Message "将把系统时区设为 Pacific Standard Time、区域设为 en-US、国家设为 244（美国）。`n`n这会改动系统级设置，需要管理员权限，原设置会自动备份。" -OkText '开始对齐' -OnOk { Start-Action 'align' '正在对齐系统…' }
})
$ui.BtnAlign2.Add_Click({ $ui.BtnAlign.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent))) })

$ui.BtnRestore.Add_Click({
    Show-Confirm -Title '恢复系统原设置' -Message '将把时区、区域、国家恢复成首次对齐前的备份值。' -OkText '恢复' -OnOk { Start-Action 'restore' '正在恢复系统设置…' }
})
$ui.BtnRestore2.Add_Click({ $ui.BtnRestore.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent))) })

$ui.BtnTrust.Add_Click({
    $s = $script:Status
    $ipText = if ($s -and $s.ip) { ("{0}（{1}, {2}）" -f $s.ip.ip, $s.ip.city, $s.ip.country) } else { '当前 IP' }
    Show-Confirm -Title '信任当前出口 IP' -Message ("把 {0} 记为 Claude 与 Codex 的固定节点。`n`n只有确认这是长期固定节点时才建议这样做，频繁更换 IP 反而是风险。" -f $ipText) -OkText '信任' -OnOk { Start-Action 'trust-ip' '正在记录…' }
})
$ui.BtnTrust2.Add_Click({ $ui.BtnTrust.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent))) })

$ui.BtnLock.Add_Click({
    $s = $script:Status
    $installed = $s -and ([int]$s.firewall.rules -gt 0)
    if ($installed) {
        Show-Confirm -Title '移除网络锁' -Message '移除后应用可以直连更新与遥测，环境约束会变弱。' -OkText '移除' -OnOk { Start-Action 'lock-remove' '正在移除网络锁…' }
    } else {
        Show-Page 'shield'
    }
})

$ui.BtnLockInstall.Add_Click({
    $s = $script:Status
    $installed = $s -and ([int]$s.firewall.rules -gt 0)
    if ($installed) {
        Show-Confirm -Title '重新应用网络锁' -Message '将先删除旧的 AI Guard 规则，再按当前安装路径重新写入。' -OkText '重新应用' -OnOk { Start-Action 'lock-install' '正在应用网络锁…' }
    } else {
        Show-Confirm -Title '启用网络锁' -Message "只允许 Claude 与 Codex 访问本机回环地址，其余出站流量全部阻断。`n`n副作用：应用无法自动更新，语音与视频通话可能不可用。更新 Store 应用前请先移除。" -OkText '启用' -OnOk { Start-Action 'lock-install' '正在应用网络锁…' }
    }
})

$ui.BtnLockRemove.Add_Click({
    $s = $script:Status
    if (-not $s -or [int]$s.firewall.rules -eq 0) { Show-Toast '当前没有安装网络锁' 'info'; return }
    Show-Confirm -Title '移除网络锁' -Message '移除后应用可以直连更新与遥测。' -OkText '移除' -OnOk { Start-Action 'lock-remove' '正在移除网络锁…' }
})

$ui.BtnOpenConfig.Add_Click({
    try { Start-Process notepad.exe $ConfigPath } catch {
        Start-Process explorer.exe "/select,`"$ConfigPath`""
    }
})
$ui.BtnOpenFolder.Add_Click({ Start-Process explorer.exe $RootDir })
$ui.BtnOpenLogDir.Add_Click({ Start-Process explorer.exe (Join-Path $RootDir 'logs') })
$ui.BtnLogs.Add_Click({ Show-Page 'log' })

$win.Add_KeyDown({
    param($s, $e)
    if ($e.Key -eq 'Escape') {
        if ($ui.Overlay.Visibility -eq 'Visible') { Hide-Overlay }
    }
})

# --- overlay ok dispatches to stored callback ---
$ui.BtnOverlayOk.Add_Click({
    $cb = $script:OverlayOk
    $script:OverlayOk = $null
    Hide-Overlay
    if ($cb) { & $cb }
})

# ---------------------------------------------------------------------------
# 启动
# ---------------------------------------------------------------------------

$autoTimer = New-Object System.Windows.Threading.DispatcherTimer
$autoTimer.Interval = [TimeSpan]::FromSeconds(300)
$autoTimer.Add_Tick({
    if (-not $script:Job -and -not $script:Busy) { Start-StatusRefresh -MaxAge 240 }
})
$autoTimer.Start()

$win.Add_Activated({
    if (-not $script:Booted) { return }
    if ($script:Job -or $script:Busy) { return }
    $stale = $true
    if ($script:Status -and $script:Status.generatedAt) {
        try {
            $age = ((Get-Date) - [datetime]::Parse($script:Status.generatedAt)).TotalSeconds
            $stale = $age -gt 90
        } catch { }
    }
    if ($stale) { Start-StatusRefresh -MaxAge 30 }
})

$win.Add_Loaded({
    Trace 'loaded enter'
    Show-Page $StartPage
    Trace 'page shown'
    Fade-In $ui.WindowRoot 360

    if ($SyncStatus -or $CaptureTo) {
        Set-Busy $true '正在检测环境…'
        Trace 'busy on'
        $file = Join-Path $env:TEMP ('aiguard-capture-' + [guid]::NewGuid().ToString('N') + '.json')
        $full = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Action status -StatusFile "{1}" -NonInteractive -MaxAge {2}' -f $Launcher, $file, $(if ($SyncStatus) { 0 } else { 45 })
        $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $full -WindowStyle Hidden -PassThru -Wait
        Trace 'status done'
        if (Test-Path $file) {
            try { Apply-Status ([IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) | ConvertFrom-Json) } catch { Trace ('apply fail: ' + $_.Exception.Message) }
            Remove-Item $file -Force -ErrorAction SilentlyContinue
        }
        Set-Busy $false
        Trace 'status applied'
    } else {
        Start-StatusRefresh -MaxAge 45
    }
    $script:Booted = $true
})

if ($CaptureTo) {
    Trace 'capture start'
    $win.Show()
    Pump 700
    Trace 'window shown'
    $win.Dispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::ApplicationIdle, [action]{})
    Pump 200
    $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap(
        [int]$ui.WindowRoot.ActualWidth, [int]$ui.WindowRoot.ActualHeight, 96, 96,
        [System.Windows.Media.PixelFormats]::Pbgra32)
    $rtb.Render($ui.WindowRoot)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $fs = [IO.File]::Create($CaptureTo)
    $enc.Save($fs)
    $fs.Close()
    $win.Close()
    return
}

[void]$win.ShowDialog()
