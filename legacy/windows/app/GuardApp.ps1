#requires -Version 5.1
param(
    [string]$CaptureTo = '',
    [string]$StartPage = 'home',
    [switch]$SyncStatus
)

$ErrorActionPreference = 'Stop'

function Trace([string]$Message) {
    if (-not $env:AIGUARD_TRACE) { return }
    try {
        $path = Join-Path $env:TEMP 'aiguard-trace.log'
        [IO.File]::AppendAllText($path, ("{0}  {1}`r`n" -f (Get-Date).ToString('HH:mm:ss.fff'), $Message), (New-Object Text.UTF8Encoding $false))
    } catch { }
}

if (-not $CaptureTo) {
    $script:InstanceMutex = New-Object System.Threading.Mutex($false, 'Local\AI-Desktop-Guard-GuardApp')
    $acquired = $false
    try { $acquired = $script:InstanceMutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }
    if (-not $acquired) {
        for ($i = 0; $i -lt 10; $i++) {
            try {
                $showEvent = [System.Threading.EventWaitHandle]::OpenExisting('Local\AI-Desktop-Guard-GuardApp-Show')
                [void]$showEvent.Set()
                $showEvent.Dispose()
                break
            } catch { Start-Sleep -Milliseconds 100 }
        }
        Trace 'single-instance: existing window signaled'
        exit 0
    }
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Xaml
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
if (-not ('GuardWindowNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class GuardWindowNative {
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
}
'@
}
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

$AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RootDir = Split-Path -Parent $AppDir
$Launcher = Join-Path $RootDir 'launcher.ps1'
$ConfigPath = Join-Path $RootDir 'config.json'
$LogPath = Join-Path $RootDir 'logs\guard.jsonl'
$LastStatusPath = Join-Path $RootDir 'state\last-status.json'
$IconPath = Join-Path $AppDir 'aiguard.ico'
$XamlPath = Join-Path $AppDir 'ui.xaml'
$script:Status = $null
$script:Job = $null
$script:OverlayOk = $null
$script:OverlayCancel = $null
$script:Exiting = $false
$script:ToastTimer = $null
$script:PageTransforms = @{}
$script:Busy = $false
$script:Booted = $false
$script:RouteView = 'direct'

function Br([string]$Hex) { return (New-Object System.Windows.Media.BrushConverter).ConvertFromString($Hex) }
function Set-Text($Element, [string]$Text) {
    if ($null -eq $Element) { return }
    if ($Element -is [System.Windows.Controls.TextBlock]) { $Element.Text = $Text }
    elseif ($Element -is [System.Windows.Controls.TextBox]) { $Element.Text = $Text }
    elseif ($Element -is [System.Windows.Controls.ContentControl]) { $Element.Content = $Text }
}
function Set-Dot($Element, [string]$Hex) { if ($Element) { $Element.Fill = Br $Hex } }
function Fade-In($Element, [int]$Ms = 200) {
    $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
    $anim.From = 0.0; $anim.To = 1.0
    $anim.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds($Ms)
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = 'EaseOut'; $anim.EasingFunction = $ease
    $Element.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $anim)
}
function Pump([int]$Ms) {
    $deadline = (Get-Date).AddMilliseconds($Ms)
    while ((Get-Date) -lt $deadline) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::Background, [action]{})
        Start-Sleep -Milliseconds 30
    }
}
function New-ClaudeMark([string]$Color, [double]$Thickness = 4.4) {
    $canvas = New-Object System.Windows.Controls.Canvas
    $canvas.Width = 100; $canvas.Height = 100
    for ($i = 0; $i -lt 12; $i++) {
        $length = if ($i % 2 -eq 0) { 34 } else { 27 }
        $rect = New-Object System.Windows.Shapes.Rectangle
        $rect.Width = $Thickness; $rect.Height = $length; $rect.RadiusX = $Thickness / 2; $rect.RadiusY = $Thickness / 2
        $rect.Fill = Br $Color
        [System.Windows.Controls.Canvas]::SetLeft($rect, 50 - ($Thickness / 2))
        [System.Windows.Controls.Canvas]::SetTop($rect, 50 - $length)
        $rotate = New-Object System.Windows.Media.RotateTransform
        $rotate.Angle = $i * 30; $rotate.CenterX = $Thickness / 2; $rotate.CenterY = $length
        $rect.RenderTransform = $rotate
        [void]$canvas.Children.Add($rect)
    }
    return $canvas
}
function New-CodexMark([string]$Color, [double]$Thickness = 5.5, [switch]$NoBox) {
    $canvas = New-Object System.Windows.Controls.Canvas
    $canvas.Width = 100; $canvas.Height = 100
    if (-not $NoBox) {
        $box = New-Object System.Windows.Shapes.Rectangle
        $box.Width = 78; $box.Height = 78; $box.RadiusX = 24; $box.RadiusY = 24
        $box.Stroke = Br $Color; $box.StrokeThickness = $Thickness
        [System.Windows.Controls.Canvas]::SetLeft($box, 11); [System.Windows.Controls.Canvas]::SetTop($box, 11)
        [void]$canvas.Children.Add($box)
    }
    $chevron = New-Object System.Windows.Shapes.Path
    $figure = New-Object System.Windows.Media.PathFigure
    $figure.StartPoint = New-Object System.Windows.Point(22, 28)
    foreach ($point in @((New-Object System.Windows.Point(44, 50)), (New-Object System.Windows.Point(22, 72)))) {
        $segment = New-Object System.Windows.Media.LineSegment; $segment.Point = $point; [void]$figure.Segments.Add($segment)
    }
    $geometry = New-Object System.Windows.Media.PathGeometry; [void]$geometry.Figures.Add($figure)
    $chevron.Data = $geometry; $chevron.Stroke = Br $Color; $chevron.StrokeThickness = $Thickness
    $chevron.StrokeStartLineCap = 'Round'; $chevron.StrokeEndLineCap = 'Round'; $chevron.StrokeLineJoin = 'Round'
    [void]$canvas.Children.Add($chevron)
    if (-not $NoBox) {
        $line = New-Object System.Windows.Shapes.Path
        $lf = New-Object System.Windows.Media.PathFigure; $lf.StartPoint = New-Object System.Windows.Point(56, 72)
        $ls = New-Object System.Windows.Media.LineSegment; $ls.Point = New-Object System.Windows.Point(78, 72); [void]$lf.Segments.Add($ls)
        $lg = New-Object System.Windows.Media.PathGeometry; [void]$lg.Figures.Add($lf)
        $line.Data = $lg; $line.Stroke = Br $Color; $line.StrokeThickness = $Thickness; $line.StrokeStartLineCap = 'Round'; $line.StrokeEndLineCap = 'Round'
        [void]$canvas.Children.Add($line)
    }
    return $canvas
}

Trace 'boot'
$reader = New-Object System.IO.StreamReader($XamlPath, [Text.Encoding]::UTF8)
$xamlText = $reader.ReadToEnd(); $reader.Close()
$xmlReader = [System.Xml.XmlReader]::Create((New-Object System.IO.StringReader($xamlText)))
$win = [System.Windows.Markup.XamlReader]::Load($xmlReader)
Trace 'xaml loaded'
[AppDomain]::CurrentDomain.add_UnhandledException({ param($s, $e) Trace ('FATAL: ' + $e.ExceptionObject.ToString()) })
$win.Dispatcher.add_UnhandledException({ param($s, $e) Trace ('DISPATCHER: ' + $e.Exception.ToString()); $e.Handled = $true })

$names = @(
    'WindowRoot', 'Shell', 'TitleBar', 'BtnMin', 'BtnClose', 'StatusPill', 'StatusDot', 'StatusPulse', 'StatusText',
    'NavHome', 'NavNetwork', 'NavDoctor', 'NavShield', 'NavLog', 'PageHome', 'PageNetwork', 'PageDoctor', 'PageShield', 'PageLog',
    'Greeting', 'GreetingSub', 'BtnRefreshHome', 'LastScanText', 'HeroDot', 'HeroTitle', 'HeroSub', 'HeroRegion', 'HeroRoute',
    'CardClaude', 'ShiftClaude', 'ClaudeMarkBig', 'ClaudeMarkChip', 'ClaudeVersion', 'ClaudeDot', 'ClaudeStatus', 'ClaudeHint', 'BtnClaude', 'ClaudeBadge', 'BtnClaudeDoctor',
    'CardCodex', 'ShiftCodex', 'CodexMarkBig', 'CodexMarkChip', 'CodexVersion', 'CodexDot', 'CodexStatus', 'CodexHint', 'BtnCodex', 'CodexBadge', 'BtnCodexDoctor',
    'EnvMeta', 'EnvTiles', 'GithubHomeStatus', 'BtnGithubHome', 'BtnDoctor', 'BtnNetwork', 'BtnLogs',
    'NetworkHeroDot', 'NetworkHeroTitle', 'NetworkHeroSub', 'RouteBadge', 'RouteBadgeText', 'NetworkRouteHint', 'BtnRouteTest', 'BtnRouteToggle', 'BtnOpenVeee', 'BtnNetworkRefresh',
    'NetworkStats', 'DomainCount', 'BtnRouteDirect', 'BtnRouteProxy', 'DomainEditor', 'DomainInput', 'BtnDomainAdd', 'RouteList', 'BtnDomainRemove', 'DomainFooterText', 'ProxyPortInput', 'BtnProxySave', 'SystemProxyText', 'RouteTestMeta', 'RouteTestResult', 'GithubBadge', 'GithubStatus', 'GithubDetail', 'BtnGithubRestore', 'BtnGithubTest', 'BtnGithubOptimize',
    'DoctorSub', 'DoctorUpdated', 'BtnDoctorPage', 'DoctorClaudeMeta', 'DoctorCodexMeta', 'DoctorClaudeList', 'DoctorCodexList',
    'LockBadge', 'LockBadgeText', 'LockDesc', 'KillSwitchStatus', 'BtnLockInstall', 'BtnLockRemove', 'SysTz', 'SysCulture', 'SysGeo', 'BtnAlign2', 'BtnRestore2', 'TrustedClaude', 'TrustedCodex', 'BtnTrust2', 'ProxyUrl', 'BtnOpenConfig', 'BtnOpenFolder',
    'BtnRefreshLogs', 'BtnOpenLogDir', 'LogList', 'Overlay', 'OverlayIcon', 'OverlayTitle', 'OverlayMessage', 'BtnOverlayCancel', 'BtnOverlayOk', 'Toast', 'ToastDot', 'ToastText'
)
$ui = @{}
foreach ($name in $names) {
    $element = $win.FindName($name)
    if ($null -eq $element) { throw "界面元素缺失：$name" }
    $ui[$name] = $element
}
if (Test-Path $IconPath) { try { $win.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([Uri]$IconPath) } catch { } }
[void]$ui.ClaudeMarkBig.Children.Add((New-ClaudeMark '#C97B5C' 3.4))
[void]$ui.ClaudeMarkChip.Children.Add((New-ClaudeMark '#C97B5C' 4.2))
[void]$ui.CodexMarkBig.Children.Add((New-CodexMark '#369C7E' 5.0))
[void]$ui.CodexMarkChip.Children.Add((New-CodexMark '#369C7E' 6.0 -NoBox))

try {
    $area = [System.Windows.SystemParameters]::WorkArea
    if ($win.Width -gt $area.Width * 0.96) { $win.Width = [math]::Round($area.Width * 0.96) }
    if ($win.Height -gt $area.Height * 0.94) { $win.Height = [math]::Round($area.Height * 0.94) }
} catch { }
$ui.TitleBar.Add_MouseLeftButtonDown({ try { $win.DragMove() } catch { } })

$script:Tray = $null
$script:TrayMenu = $null
$script:TrayHintShown = $false
$script:ShowEvent = $null
$script:ShowListener = $null
function Show-GuardWindow {
    Trace 'show-guard-window'
    try {
        if ($win.WindowState -eq 'Minimized') { $win.WindowState = 'Normal' }
        if (-not $win.IsVisible) { $win.Show() }
        $interop = New-Object System.Windows.Interop.WindowInteropHelper($win)
        if ($interop.Handle -ne [IntPtr]::Zero) { [void][GuardWindowNative]::ShowWindow($interop.Handle, 9) }
    } catch { Trace ('show-guard-window failed: ' + $_.Exception.Message) }
    $win.Activate()
    try { $win.Topmost = $true; $win.Topmost = $false; [void]$win.Focus() } catch { }
}
function Hide-To-Tray {
    Trace 'hide-to-tray'
    if (-not $script:Tray) { $win.WindowState = 'Minimized'; return }
    $wasMinimized = ($win.WindowState -eq 'Minimized')
    $win.Hide()
    if ($wasMinimized) { $win.WindowState = 'Normal' }
    if (-not $script:TrayHintShown) {
        $script:TrayHintShown = $true
        try { $script:Tray.ShowBalloonTip(2200, 'AI 环境守卫', '已最小化到右下角通知区域，单击托盘图标重新打开。', [System.Windows.Forms.ToolTipIcon]::None) } catch { }
    }
}
if (-not $CaptureTo) {
    try {
        $tray = New-Object System.Windows.Forms.NotifyIcon
        if (Test-Path $IconPath) { $tray.Icon = New-Object System.Drawing.Icon -ArgumentList $IconPath } else { $tray.Icon = [System.Drawing.SystemIcons]::Application }
        $tray.Text = 'AI 环境守卫'
        $trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
        $itemOpen = New-Object System.Windows.Forms.ToolStripMenuItem
        $itemOpen.Text = '打开 AI 环境守卫'
        $itemOpen.Add_Click({ Show-GuardWindow })
        $itemSeparator = New-Object System.Windows.Forms.ToolStripSeparator
        $itemExit = New-Object System.Windows.Forms.ToolStripMenuItem
        $itemExit.Text = '退出'
        $itemExit.Add_Click({
            $script:Exiting = $true
            try { $script:Tray.Visible = $false; $script:Tray.Dispose() } catch { }
            $script:Tray = $null
            $win.Close()
        })
        [void]$trayMenu.Items.Add($itemOpen)
        [void]$trayMenu.Items.Add($itemSeparator)
        [void]$trayMenu.Items.Add($itemExit)
        $tray.ContextMenuStrip = $trayMenu
        $tray.Add_MouseClick({
            param($sender, $e)
            if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Show-GuardWindow }
        })
        $tray.Visible = $true
        $script:Tray = $tray
        $script:TrayMenu = $trayMenu
    } catch { Trace ('tray init failed: ' + $_.Exception.ToString()) }
}
if (-not $CaptureTo) {
    try {
        $script:ShowEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'Local\AI-Desktop-Guard-GuardApp-Show')
        $showListener = New-Object System.Windows.Threading.DispatcherTimer
        $showListener.Interval = [TimeSpan]::FromMilliseconds(400)
        $showListener.Add_Tick({
            try {
                if ($script:ShowEvent -and $script:ShowEvent.WaitOne(0)) {
                    Trace 'single-instance: wake existing window'
                    Show-GuardWindow
                }
            } catch { }
        })
        $showListener.Start()
        $script:ShowListener = $showListener
    } catch { Trace ('show listener init failed: ' + $_.Exception.Message) }
}
$win.Add_StateChanged({
    Trace ('state-changed ' + $win.WindowState)
    if ($win.WindowState -eq 'Minimized' -and $script:Tray) { Hide-To-Tray }
})
$win.Add_Closed({
    Trace 'window-closed'
    try { if ($script:ShowListener) { $script:ShowListener.Stop() } } catch { }
    try { if ($script:ShowEvent) { $script:ShowEvent.Dispose() } } catch { }
    $script:ShowListener = $null; $script:ShowEvent = $null
    try { if ($script:Tray) { $script:Tray.Visible = $false; $script:Tray.Dispose() } } catch { }
    try { if ($script:TrayMenu) { $script:TrayMenu.Dispose() } } catch { }
    $script:Tray = $null; $script:TrayMenu = $null
    if (-not $CaptureTo) { try { $win.Dispatcher.BeginInvokeShutdown([System.Windows.Threading.DispatcherPriority]::Background) } catch { } }
})
function Close-GuardWindow {
    $script:Exiting = $true
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fade.To = 0; $fade.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds(120)
    $win.BeginAnimation([System.Windows.Window]::OpacityProperty, $fade)
    $timer = New-Object System.Windows.Threading.DispatcherTimer; $timer.Interval = [TimeSpan]::FromMilliseconds(130)
    $timer.Add_Tick({ $timer.Stop(); $win.Close() }); $timer.Start()
}
function Show-CloseConfirm {
    if ($ui.Overlay.Visibility -eq 'Visible') { return }
    Show-Confirm -Title '关闭 AI 环境守卫' -Message "默认最小化到右下角托盘，窗口会从任务栏收起。`n后台刷新、代理容错和断线守护继续运行。`n`n只有选择「退出程序」才会真正关闭界面。" -OkText '最小化到托盘' -OnOk { Hide-To-Tray } -CancelText '退出程序' -OnCancel { Close-GuardWindow }
}
$win.Add_Closing({ param($s, $e) if (-not $script:Exiting -and -not $CaptureTo) { $e.Cancel = $true; Show-CloseConfirm } })
$ui.BtnMin.Add_Click({ Hide-To-Tray })
$ui.BtnClose.Add_Click({ $win.Close() })
function Add-CardHover($Card, $Shift, [string]$Border) {
    $Card.Add_MouseEnter({
        $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
        $anim.To = -3; $anim.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds(150)
        $Shift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $anim)
        $Card.BorderBrush = Br $Border
    }.GetNewClosure())
    $Card.Add_MouseLeave({
        $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
        $anim.To = 0; $anim.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds(180)
        $Shift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $anim)
        $Card.BorderBrush = Br $Border
    }.GetNewClosure())
}
Add-CardHover $ui.CardClaude $ui.ShiftClaude '#E8C8BA'
Add-CardHover $ui.CardCodex $ui.ShiftCodex '#B9DCD0'

function Hide-Toast {
    if ($script:ToastTimer) { $script:ToastTimer.Stop() }
    $ui.Toast.Visibility = 'Collapsed'
}
function Show-Toast([string]$Text, [string]$Kind = 'ok') {
    $color = switch ($Kind) { 'ok' { '#69D2B0' } 'warn' { '#F3C86B' } 'fail' { '#FB8D9F' } default { '#B8A9FF' } }
    if ($script:ToastTimer) { $script:ToastTimer.Stop() }
    Set-Dot $ui.ToastDot $color; Set-Text $ui.ToastText $Text
    $ui.Toast.Visibility = 'Visible'; Fade-In $ui.Toast 170
    $script:ToastTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:ToastTimer.Interval = [TimeSpan]::FromSeconds(3.2)
    $script:ToastTimer.Add_Tick({ Hide-Toast }); $script:ToastTimer.Start()
}
function Hide-Overlay { $ui.Overlay.Visibility = 'Collapsed'; $script:OverlayOk = $null; $script:OverlayCancel = $null }
function Show-Message([string]$Title, [string]$Message, [string]$OkText = '知道了') {
    $ui.OverlayIcon.Text = [char]0xE946
    Set-Text $ui.OverlayTitle $Title; Set-Text $ui.OverlayMessage $Message; Set-Text $ui.BtnOverlayOk $OkText
    $ui.BtnOverlayCancel.Visibility = 'Collapsed'; $script:OverlayOk = $null; $script:OverlayCancel = $null; $ui.Overlay.Visibility = 'Visible'; Fade-In $ui.Overlay 130
}
function Show-Confirm {
    param([string]$Title, [string]$Message, [string]$OkText = '确定', [scriptblock]$OnOk, [string]$CancelText = '取消', [scriptblock]$OnCancel)
    $ui.OverlayIcon.Text = [char]0xE7BA
    Set-Text $ui.OverlayTitle $Title; Set-Text $ui.OverlayMessage $Message; Set-Text $ui.BtnOverlayOk $OkText
    Set-Text $ui.BtnOverlayCancel $CancelText
    $ui.BtnOverlayCancel.Visibility = 'Visible'; $script:OverlayOk = $OnOk; $script:OverlayCancel = $OnCancel; $ui.Overlay.Visibility = 'Visible'; Fade-In $ui.Overlay 130
}
$ui.BtnOverlayCancel.Add_Click({ $callback = $script:OverlayCancel; Hide-Overlay; if ($callback) { & $callback } })
$ui.BtnOverlayOk.Add_Click({ $callback = $script:OverlayOk; Hide-Overlay; if ($callback) { & $callback } })

$pages = @{ home = $ui.PageHome; network = $ui.PageNetwork; doctor = $ui.PageDoctor; shield = $ui.PageShield; log = $ui.PageLog }
$navs = @{ home = $ui.NavHome; network = $ui.NavNetwork; doctor = $ui.NavDoctor; shield = $ui.NavShield; log = $ui.NavLog }
function Show-Page([string]$Name) {
    if (-not $pages.ContainsKey($Name)) { $Name = 'home' }
    foreach ($key in $pages.Keys) { $pages[$key].Visibility = if ($key -eq $Name) { 'Visible' } else { 'Collapsed' } }
    $navs[$Name].IsChecked = $true
    $page = $pages[$Name]
    if (-not $script:PageTransforms.ContainsKey($Name)) {
        $transform = New-Object System.Windows.Media.TranslateTransform
        $page.RenderTransform = $transform; $script:PageTransforms[$Name] = $transform
    }
    $slide = New-Object System.Windows.Media.Animation.DoubleAnimation
    $slide.From = 8; $slide.To = 0; $slide.Duration = [System.Windows.Duration][TimeSpan]::FromMilliseconds(190)
    $script:PageTransforms[$Name].BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $slide)
    Fade-In $page 190
    if ($Name -eq 'log') { Refresh-Logs }
}
$ui.NavHome.Add_Checked({ Show-Page 'home' })
$ui.NavNetwork.Add_Checked({ Show-Page 'network' })
$ui.NavDoctor.Add_Checked({ Show-Page 'doctor' })
$ui.NavShield.Add_Checked({ Show-Page 'shield' })
$ui.NavLog.Add_Checked({ Show-Page 'log' })

$statusColor = @{ PASS = '#48B995'; WARN = '#E5AA45'; FAIL = '#E9778B'; INFO = '#8D7FE1' }
function Check-Of($App, [string]$Name) {
    if ($null -eq $App -or $null -eq $App.checks) { return $null }
    foreach ($check in $App.checks) { if ($check.name -eq $Name) { return $check } }
    return $null
}
function Apply-Header($Status) {
    $fail = [int]$Status.health.fail; $warn = [int]$Status.health.warn; $proxyOk = [bool]$Status.proxy.ok
    $fo = $Status.failover; $failOpen = [bool]($fo -and $fo.failOpen)
    $proxyLabel = if ($fo -and $fo.activeTool -and $fo.mode -eq 'proxy') { [string]$fo.activeTool } else { '当前代理' }
    if (-not $proxyOk) {
        if ($failOpen) {
            Set-Dot $ui.StatusDot '#E5AA45'; Set-Dot $ui.HeroDot '#E5AA45'; Set-Text $ui.StatusText '直连兜底中'
            Set-Text $ui.HeroTitle '代理暂时都不可用，Kimi 仍可用'
            Set-Text $ui.GreetingSub '已清空失效代理并切直连，代理恢复后自动切回'
        } else {
            Set-Dot $ui.StatusDot '#E9778B'; Set-Dot $ui.HeroDot '#E9778B'; Set-Text $ui.StatusText '所有代理不可用'
            Set-Text $ui.HeroTitle '没有检测到可用本机代理'
            Set-Text $ui.GreetingSub 'Kimi Code 与国内服务可直连；启动任一代理后自动接管'
        }
    } elseif ($fail -gt 0) {
        Set-Dot $ui.StatusDot '#E9778B'; Set-Dot $ui.HeroDot '#E5AA45'; Set-Text $ui.StatusText ("{0} 项需要处理" -f $fail)
        Set-Text $ui.HeroTitle '还有一点点小状况'; Set-Text $ui.GreetingSub ("有 {0} 项阻断，查看体检就能定位原因" -f $fail)
    } elseif ($warn -gt 0) {
        Set-Dot $ui.StatusDot '#E5AA45'; Set-Dot $ui.HeroDot '#48B995'; Set-Text $ui.StatusText ("基本稳定 · {0} 项提醒" -f $warn)
        Set-Text $ui.HeroTitle '今天也稳稳在线'; Set-Text $ui.GreetingSub '环境可以启动，提醒项可在体检报告中查看'
    } else {
        Set-Dot $ui.StatusDot '#48B995'; Set-Dot $ui.HeroDot '#48B995'; Set-Text $ui.StatusText '环境稳定'
        Set-Text $ui.HeroTitle '今天也稳稳在线'; Set-Text $ui.GreetingSub '环境已就绪，可以安心启动 Claude 或 Codex'
    }
    Set-Dot $ui.StatusPulse $ui.StatusDot.Fill.ToString()
    $hour = (Get-Date).Hour
    $hello = if ($hour -lt 5) { '夜深了' } elseif ($hour -lt 11) { '早上好' } elseif ($hour -lt 18) { '下午好' } else { '晚上好' }
    Set-Text $ui.Greeting ("{0}，{1}" -f $hello, $env:USERNAME)
    if ($Status.ip) {
        Set-Text $ui.HeroSub ("{0}, {1} · {2} · 海外走 {3}，国内走直连" -f $Status.ip.region, $Status.ip.country, $Status.ip.ip, $proxyLabel)
        Set-Text $ui.HeroRegion ("{0}, {1}" -f $Status.ip.region, $Status.ip.country)
    } else {
        Set-Text $ui.HeroRegion '地区未知'
        if ($failOpen) { Set-Text $ui.HeroSub '直连兜底：固定端口容错转发已生效，代理恢复后自动切回' }
    }
    if ($Status.routing.Enabled) {
        Set-Text $ui.HeroRoute $(if ($Status.routing.Effective) { "智能分流 · $($Status.routing.Domains.Count) 域名 + $($Status.routing.Suffixes.Count) 后缀" } else { '分流规则待修复' })
    } else { Set-Text $ui.HeroRoute '智能分流未启用' }
    try { Set-Text $ui.LastScanText ([datetime]::Parse($Status.generatedAt).ToString('HH:mm:ss')) } catch { }
}
function Apply-Card([string]$Key, $App) {
    $isClaude = $Key -eq 'claude'
    $version = if ($isClaude) { $ui.ClaudeVersion } else { $ui.CodexVersion }
    $dot = if ($isClaude) { $ui.ClaudeDot } else { $ui.CodexDot }
    $status = if ($isClaude) { $ui.ClaudeStatus } else { $ui.CodexStatus }
    $hint = if ($isClaude) { $ui.ClaudeHint } else { $ui.CodexHint }
    $badge = if ($isClaude) { $ui.ClaudeBadge } else { $ui.CodexBadge }
    $button = if ($isClaude) { $ui.BtnClaude } else { $ui.BtnCodex }
    if (-not $App.installed) {
        Set-Text $version '未安装'; Set-Dot $dot '#E9778B'; Set-Text $status '找不到应用'; Set-Text $hint $App.error
        $badge.Visibility = 'Collapsed'; $button.IsEnabled = $false; return
    }
    Set-Text $version ("v{0}" -f $App.version); if (-not $script:Busy) { $button.IsEnabled = $true }
    if ([int]$App.running -gt 0) {
        Set-Dot $dot '#48B995'; Set-Text $status '正在运行'; Set-Text $hint ("{0} 个进程 · 重启后参数才会更新" -f $App.running)
        $badge.Visibility = 'Visible'; Set-Text $button $(if ($isClaude) { '重启 Claude' } else { '重启 Codex' })
    } elseif ($App.regionChanged) {
        Set-Dot $dot '#E5AA45'; Set-Text $status '地区已变化'; Set-Text $hint '点击启动确认新地区'; $badge.Visibility = 'Collapsed'
    } elseif ([int]$App.failures -gt 0) {
        Set-Dot $dot '#E9778B'; Set-Text $status ("{0} 项阻断" -f $App.failures); Set-Text $hint '点启动或查看检查定位原因'; $badge.Visibility = 'Collapsed'
    } else {
        Set-Dot $dot '#48B995'; Set-Text $status '就绪'; Set-Text $hint '同地区 IP 可变 · 代理与隐私参数已就绪'; $badge.Visibility = 'Collapsed'
    }
}
function Apply-Tiles($Status) {
    $items = New-Object System.Collections.ArrayList
    $fo = $Status.failover; $failOpen = [bool]($fo -and $fo.failOpen)
    $failLabel = if ($Status.proxy.ok) { '已连接' } elseif ($failOpen) { '直连兜底' } else { '不可用' }
    $failHint = if ($Status.proxy.ok) { if ($fo) { "$($fo.activeTool) · $($Status.proxy.url)" } else { $Status.proxy.url } } elseif ($failOpen) { '固定端口容错转发直连可用' } else { $Status.proxy.url }
    $failDot = if ($Status.proxy.ok) { '#48B995' } elseif ($failOpen) { '#E5AA45' } else { '#E9778B' }
    [void]$items.Add([pscustomobject]@{ Label = 'AI 代理链路'; Value = $failLabel; Hint = $failHint; Dot = $failDot })
    [void]$items.Add([pscustomobject]@{ Label = '出口地区'; Value = $(if ($Status.ip) { "$($Status.ip.region), $($Status.ip.country)" } else { '—' }); Hint = $(if ($Status.ip) { $Status.ip.ip } else { '无法读取' }); Dot = '#8D7FE1' })
    [void]$items.Add([pscustomobject]@{ Label = '智能分流'; Value = $(if ($Status.routing.Enabled) { if ($Status.routing.Effective) { '运行中' } else { '待修复' } } else { '未启用' }); Hint = "$($Status.routing.Domains.Count) 域名 · $($Status.routing.Suffixes.Count) 后缀"; Dot = $(if ($Status.routing.Effective) { '#48B995' } elseif ($Status.routing.Enabled) { '#E5AA45' } else { '#A29EB2' }) })
    $dns = Check-Of $Status.apps.claude 'DNS 出口'
    [void]$items.Add([pscustomobject]@{ Label = 'DNS 出口'; Value = $(if ($Status.dns) { '已检测' } else { '—' }); Hint = $(if ($Status.dns) { $Status.dns.ip } else { '未返回结果' }); Dot = $statusColor[$dns.status] })
    $ui.EnvTiles.ItemsSource = $items
    try { Set-Text $ui.EnvMeta ("刷新于 {0}" -f [datetime]::Parse($Status.generatedAt).ToString('HH:mm:ss')) } catch { }
}
function Apply-RouteList($Route) {
    $rows = New-Object System.Collections.ArrayList
    $isDirect = $script:RouteView -eq 'direct'
    $ui.BtnRouteDirect.Background = Br $(if ($isDirect) { '#E9E3FC' } else { '#FFFFFF' })
    $ui.BtnRouteProxy.Background = Br $(if ($isDirect) { '#FFFFFF' } else { '#E9E3FC' })
    $ui.DomainEditor.Visibility = if ($isDirect) { 'Visible' } else { 'Collapsed' }
    $ui.BtnDomainRemove.Visibility = if ($isDirect) { 'Visible' } else { 'Collapsed' }
    if ($isDirect) {
        foreach ($suffix in @($Route.Suffixes)) { [void]$rows.Add([pscustomobject]@{ Domain = '*.' + $suffix; IsCustom = $false; Kind = '后缀'; BadgeBg = '#E4F3ED'; BadgeColor = '#4B927D' }) }
        $custom = @($Route.CustomDomains)
        foreach ($domain in @($Route.Domains)) {
            $isCustom = $custom -contains $domain
            [void]$rows.Add([pscustomobject]@{ Domain = $domain; IsCustom = $isCustom; Kind = $(if ($isCustom) { '自定义' } else { '内置' }); BadgeBg = $(if ($isCustom) { '#E8E2FA' } else { '#F0EEF4' }); BadgeColor = $(if ($isCustom) { '#7563CF' } else { '#9992A3' }) })
        }
        Set-Text $ui.DomainCount "$($Route.Domains.Count) 个域名 + $($Route.Suffixes.Count) 个后缀"
        Set-Text $ui.DomainFooterText '规则来源见 rules\SOURCES.md'
    } else {
        foreach ($domain in @($Route.ProxyDomains)) { [void]$rows.Add([pscustomobject]@{ Domain = $domain; IsCustom = $false; Kind = 'PROXY'; BadgeBg = '#E4F3ED'; BadgeColor = '#4B927D' }) }
        Set-Text $ui.DomainCount "$($Route.ProxyDomains.Count) 个海外域名 · 未命中也走当前代理"
        Set-Text $ui.DomainFooterText '海外规则优先于国内规则 · 只读名单'
    }
    $ui.RouteList.ItemsSource = $rows
}
function Apply-Network($Status) {
    $route = $Status.routing
    $fo = $Status.failover; $failOpen = [bool]($fo -and $fo.failOpen)
    $proxyLabel = if ($fo -and $fo.activeTool -and $fo.mode -eq 'proxy') { [string]$fo.activeTool } else { '当前代理' }
    Set-Dot $ui.NetworkHeroDot $(if ($route.ProxyOk) { '#48B995' } elseif ($failOpen) { '#E5AA45' } else { '#E9778B' })
    Set-Text $ui.NetworkHeroTitle $(if ($route.ProxyOk) { "$proxyLabel 已连接" } elseif ($failOpen) { '已切换直连兜底' } else { '代理未连接' })
    Set-Text $ui.NetworkHeroSub $(if ($Status.ip) { "出口 $($Status.ip.ip) · $($Status.ip.region), $($Status.ip.country)" } elseif ($failOpen) { '无可用本机代理 · Kimi Code / 国内直连可用 · 代理恢复后自动接管' } else { '暂时无法读取代理出口' })
    if ($route.Enabled) {
        Set-Text $ui.RouteBadgeText $(if ($route.Effective) { '分流运行中' } else { "$($route.MissingRules) 条规则缺失" })
        Set-Text $ui.BtnRouteToggle $(if ($route.Effective) { '关闭智能分流' } else { '修复分流规则' })
        Set-Text $ui.NetworkRouteHint $(if ($route.Effective) { "本机 PAC 运行中 · $($route.Domains.Count) 域名 + $($route.Suffixes.Count) 后缀" } else { '点「修复分流规则」重新生成 PAC 并补齐兜底规则' })
    } else {
        Set-Text $ui.RouteBadgeText '未启用'; Set-Text $ui.BtnRouteToggle '启用智能分流'; Set-Text $ui.NetworkRouteHint '启用前自动备份，关闭不会停止当前代理'
    }
    if ($route.AutoConfigUrl -and $route.AutoConfigUrl -ne $route.PacUrl) { Set-Text $ui.NetworkRouteHint "检测到其他 PAC：$($route.AutoConfigUrl)，请先确认它与本工具不冲突" }
    $stats = New-Object System.Collections.ArrayList
    [void]$stats.Add([pscustomobject]@{ Label = 'HTTP 代理'; Value = $(if ($route.ProxyOk) { '可用' } else { '不可用' }); Hint = $route.ProxyUrl })
    [void]$stats.Add([pscustomobject]@{ Label = 'SOCKS5'; Value = $(if ($route.SocksUrl) { $route.SocksUrl } else { '—' }); Hint = '由当前代理提供' })
    [void]$stats.Add([pscustomobject]@{ Label = '直连出口'; Value = $(if ($Status.direct) { $Status.direct.country } else { '—' }); Hint = $(if ($Status.direct) { $Status.direct.ip } else { '无法读取' }) })
    [void]$stats.Add([pscustomobject]@{ Label = '自动容错'; Value = $(if ($fo -and $fo.failOpen) { '直连兜底' } elseif ($route.ProxyOk) { '自动切换' } else { '待恢复' }); Hint = $(if ($fo -and $fo.lastProbeAt) { '上次探测 ' + $fo.lastProbeAt } else { '未巡检' }) })
    $ui.NetworkStats.ItemsSource = $stats
    Apply-RouteList $route
    if (-not $ui.ProxyPortInput.IsKeyboardFocused) { try { Set-Text $ui.ProxyPortInput ([Uri]$route.ConfiguredUrl).Port } catch { } }
    Set-Text $ui.SystemProxyText "系统代理：$($route.SystemProxy) · PAC $(if ($route.PacOk) { '正常' } else { '未运行' }) · 兜底 $($route.BypassCount) 条"
    if ($route.LastTest) {
        $test = $route.LastTest
        Set-Text $ui.RouteTestMeta ([datetime]::Parse($test.At).ToString('HH:mm:ss'))
        $lines = @($test.Results | ForEach-Object { "$($_.Name)：$($_.SystemRoute) · HTTP $($_.HttpCode) · $(if ($_.Ok) { '符合预期' } else { '需检查' })" })
        Set-Text $ui.RouteTestResult ($lines -join "`n")
        $ui.RouteTestResult.Foreground = Br $(if ($test.Ok) { '#548E7C' } else { '#C57B65' })
    }
    $github = $Status.github
    if ($github) {
        Set-Text $ui.GithubBadge $(if ($github.SshOptimized) { '已优化' } else { '可优化' })
        Set-Text $ui.GithubStatus $(if ($github.SshOptimized) { 'HTTPS / SSH 均走当前代理 · SSH 443 通道' } else { 'HTTPS 走当前代理 · SSH 仍使用默认通道' })
        if ($github.LastTest) {
            $test = $github.LastTest
            Set-Text $ui.GithubDetail "HTTPS $($test.HttpsMs) ms · SSH $($test.SshMs) ms · $(if ($test.Ok) { '两项均通过' } else { '需要检查' })"
            $ui.GithubDetail.Foreground = Br $(if ($test.Ok) { '#548E7C' } else { '#C57B65' })
        } else { Set-Text $ui.GithubDetail '一键优化 Git 全局代理与 SSH，原配置自动备份' }
        Set-Text $ui.BtnGithubOptimize $(if ($github.SshOptimized) { '重新优化' } else { '一键优化' })
        Set-Text $ui.GithubHomeStatus $(if ($github.LastTest -and $github.LastTest.Ok) { "已优化 · HTTPS $($github.LastTest.HttpsMs) ms · SSH $($github.LastTest.SshMs) ms" } elseif ($github.SshOptimized) { '已启用 HTTPS / SSH 443 代理通道' } else { 'HTTPS 与 SSH 443 一键优化' })
        Set-Text $ui.BtnGithubHome $(if ($github.SshOptimized) { '重新优化 GitHub' } else { '一键优化 GitHub' })
    }
}
function Apply-Doctor($Status) {
    foreach ($key in @('claude', 'codex')) {
        $app = $Status.apps.$key
        $list = if ($key -eq 'claude') { $ui.DoctorClaudeList } else { $ui.DoctorCodexList }
        $meta = if ($key -eq 'claude') { $ui.DoctorClaudeMeta } else { $ui.DoctorCodexMeta }
        if (-not $app.installed) { $list.ItemsSource = @([pscustomobject]@{ Name = '未安装'; Detail = $app.error; Dot = '#E9778B' }); Set-Text $meta '未安装'; continue }
        $rows = New-Object System.Collections.ArrayList
        foreach ($check in $app.checks) { [void]$rows.Add([pscustomobject]@{ Name = $check.name; Detail = $check.detail; Dot = $statusColor[$check.status] }) }
        $list.ItemsSource = $rows
        Set-Text $meta ("v{0} · 通过 {1} · 提醒 {2} · 阻断 {3}" -f $app.version, @($app.checks | Where-Object status -eq 'PASS').Count, @($app.checks | Where-Object status -eq 'WARN').Count, @($app.checks | Where-Object status -eq 'FAIL').Count)
    }
    try { Set-Text $ui.DoctorUpdated ([datetime]::Parse($Status.generatedAt).ToString('HH:mm:ss')) } catch { }
}
function Apply-Shield($Status) {
    $rules = [int]$Status.firewall.rules
    Set-Text $ui.LockBadgeText $(if ($rules) { "已启用 · $rules 条" } else { '未启用' })
    $ui.LockBadge.Background = Br $(if ($rules) { '#E4F4ED' } else { '#F0EDF5' })
    Set-Text $ui.LockDesc $(if ($rules) { 'Claude 与 Codex 只能访问本机回环，直连 DNS、QUIC、遥测与自动更新均被阻断。' } else { '只允许 Claude / Codex 访问本机回环，其余出站全部阻断。' })
    Set-Text $ui.BtnLockInstall $(if ($rules) { '重新应用' } else { '启用网络锁' })
    $cg = $Status.connectionGuard
    if ($cg) {
        if (-not $cg.enabled) { $killText = '断线自动切断：已关闭（config.json → connectionGuard.enabled）' }
        elseif ($cg.running) {
            $killText = '断线自动切断：守护中 · 代理断开时立即结束 Claude / Codex'
            if ([int]$cg.kills -gt 0) { $killText += ("（已切断 {0} 次）" -f [int]$cg.kills) }
        } else {
            $killText = '断线自动切断：守护未运行（运行 kill-switch-install 或重启守卫）'
        }
    } else {
        $killText = '断线自动切断：状态未知'
    }
    Set-Text $ui.KillSwitchStatus $killText
    $tzOk = $Status.system.timezone -eq $Status.system.expectedTimezone
    Set-Text $ui.SysTz "$($Status.system.timezone) · $(if ($tzOk) { '已对齐' } else { '未对齐' })"
    $cultureOk = $Status.system.culture -eq $Status.system.expectedCulture
    Set-Text $ui.SysCulture "$($Status.system.culture) · $(if ($cultureOk) { '已对齐' } else { '未对齐' })"
    $geoOk = [int]$Status.system.geoId -eq [int]$Status.system.expectedGeoId
    Set-Text $ui.SysGeo "$($Status.system.geoId) · $(if ($geoOk) { '已对齐' } else { '未对齐' })"
    Set-Text $ui.TrustedClaude $(if ($Status.apps.claude.trustedRegion) { $Status.apps.claude.trustedRegion } else { '尚未记录' })
    Set-Text $ui.TrustedCodex $(if ($Status.apps.codex.trustedRegion) { $Status.apps.codex.trustedRegion } else { '尚未记录' })
    Set-Text $ui.ProxyUrl $Status.proxy.url
}
function Apply-Status($Status) {
    $script:Status = $Status
    Apply-Header $Status; Apply-Card 'claude' $Status.apps.claude; Apply-Card 'codex' $Status.apps.codex
    Apply-Tiles $Status; Apply-Network $Status; Apply-Doctor $Status; Apply-Shield $Status
}

$script:Timer = New-Object System.Windows.Threading.DispatcherTimer
$script:Timer.Interval = [TimeSpan]::FromMilliseconds(220)
function Set-Busy([bool]$Busy, [string]$Text = '') {
    $script:Busy = $Busy
    foreach ($button in @($ui.BtnClaude, $ui.BtnCodex, $ui.BtnDoctor, $ui.BtnDoctorPage, $ui.BtnRefreshHome, $ui.BtnAlign2, $ui.BtnRestore2, $ui.BtnTrust2, $ui.BtnLockInstall, $ui.BtnLockRemove, $ui.BtnNetworkRefresh, $ui.BtnRouteToggle, $ui.BtnRouteTest, $ui.BtnDomainAdd, $ui.BtnDomainRemove, $ui.BtnProxySave, $ui.BtnGithubRestore, $ui.BtnGithubTest, $ui.BtnGithubOptimize, $ui.BtnGithubHome)) { $button.IsEnabled = -not $Busy }
    if ($Busy -and $Text) { Set-Text $ui.StatusText $Text }
    if (-not $Busy) { $ui.StatusPulse.Opacity = 0 }
}
function Stop-QuietJob {
    if ($script:Job -and $script:Job.Quiet) {
        try {
            if (-not $script:Job.Proc.HasExited) {
                Start-Process -FilePath 'taskkill.exe' -ArgumentList "/PID $($script:Job.Proc.Id) /T /F" -WindowStyle Hidden -Wait -ErrorAction SilentlyContinue
            }
        } catch { }
        try { if (-not $script:Job.Proc.HasExited) { $script:Job.Proc.Kill() } } catch { }
        if ($script:Job.StatusFile) { Remove-Item $script:Job.StatusFile -Force -ErrorAction SilentlyContinue }
        $script:Job = $null
        if ($script:Status) { try { Set-Text $ui.LastScanText ([datetime]::Parse($script:Status.generatedAt).ToString('HH:mm:ss')) } catch { } }
    }
}
function Start-Launcher {
    param([string]$ArgLine, [string]$Kind, [string]$App = '', [switch]$Elevated, [string]$StatusFile = '')
    if ($script:Job) { return $false }
    $full = '-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $Launcher, $ArgLine
    try {
        if ($Elevated) { $process = Start-Process powershell.exe -ArgumentList $full -Verb RunAs -WindowStyle Hidden -PassThru }
        else { $process = Start-Process powershell.exe -ArgumentList $full -WindowStyle Hidden -PassThru }
    } catch { Set-Busy $false; Show-Toast "操作已取消：$($_.Exception.Message)" 'warn'; return $false }
    $script:Job = [pscustomobject]@{ Proc = $process; Kind = $Kind; App = $App; StatusFile = $StatusFile; Started = Get-Date }
    return $true
}
function Get-LogTailText([int]$Count = 4) {
    try {
        if (-not (Test-Path $LogPath)) { return '' }
        $lines = @([IO.File]::ReadAllLines($LogPath, [Text.Encoding]::UTF8) | Select-Object -Last $Count)
        $out = @()
        foreach ($line in $lines) {
            try { $entry = $line | ConvertFrom-Json; $out += "$($entry.event) $($entry.error)" } catch { }
        }
        return $out -join "`n"
    } catch { return '' }
}
function Save-StatusSnapshot($Status) {
    try {
        $json = $Status | ConvertTo-Json -Depth 8 -Compress
        [IO.File]::WriteAllText($LastStatusPath, $json, (New-Object Text.UTF8Encoding $false))
    } catch { Trace $_.Exception.ToString() }
}
function Load-StatusSnapshot {
    try {
        if (-not (Test-Path $LastStatusPath)) { return $null }
        return ([IO.File]::ReadAllText($LastStatusPath, [Text.Encoding]::UTF8) | ConvertFrom-Json)
    } catch { return $null }
}
function Start-StatusRefresh([int]$MaxAge = 45, [switch]$Quiet) {
    if ($script:Job) {
        if ($script:Job.Quiet -and -not $Quiet) { Stop-QuietJob } else { return }
    }
    $file = Join-Path $env:TEMP ('aiguard-status-' + [guid]::NewGuid().ToString('N') + '.json')
    if ($Quiet -and $script:Status) { Set-Text $ui.LastScanText '正在后台刷新…' }
    else { Set-Busy $true '正在检测环境…' }
    [void](Start-Launcher -ArgLine "-Action status -StatusFile `"$file`" -NonInteractive -MaxAge $MaxAge -EnsureProxy" -Kind status -StatusFile $file)
    if ($script:Job) { $script:Job | Add-Member -NotePropertyName Quiet -NotePropertyValue ([bool]$Quiet) -Force }
}
function Start-Launch([string]$Key, [switch]$CloseRunning, [switch]$AcceptNewRegion) {
    if ($script:Job -and $script:Job.Quiet) { Stop-QuietJob }
    if ($script:Job) { return }
    $args = "-Action launch -App $Key -NonInteractive"
    if ($CloseRunning) { $args += ' -CloseRunning' }
    if ($AcceptNewRegion) { $args += ' -AcceptNewRegion' }
    Set-Busy $true '正在安全启动…'; [void](Start-Launcher -ArgLine $args -Kind launch -App $Key)
}
function Start-Action {
    param([string]$Action, [string]$Label, [string]$ExtraArgs = '', [switch]$Elevated, [string]$Kind = 'action', [string]$StatusFile = '')
    if ($script:Job -and $script:Job.Quiet) { Stop-QuietJob }
    if ($script:Job) { return }
    Set-Busy $true $Label
    [void](Start-Launcher -ArgLine "-Action $Action -NonInteractive -Force $ExtraArgs" -Kind $Kind -App $Action -Elevated:$Elevated -StatusFile $StatusFile)
}
function Complete-Job {
    $job = $script:Job; if ($null -eq $job -or -not $job.Proc.HasExited) { return }
    $code = 0; try { $code = $job.Proc.ExitCode } catch { $code = -1 }
    $tail = Get-LogTailText 5; $script:Job = $null; Set-Busy $false
    if ($job.Kind -eq 'status') {
        $ok = $false
        if ($job.StatusFile -and (Test-Path $job.StatusFile)) {
            try {
                $fresh = [IO.File]::ReadAllText($job.StatusFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
                Apply-Status $fresh; Save-StatusSnapshot $fresh; $ok = $true
                Trace ("status applied (quiet=$($job.Quiet))")
            } catch { Trace $_.Exception.ToString() }
            Remove-Item $job.StatusFile -Force -ErrorAction SilentlyContinue
        }
        if (-not $ok) {
            if ($job.Quiet -and $script:Status) {
                try { Set-Text $ui.LastScanText ([datetime]::Parse($script:Status.generatedAt).ToString('HH:mm:ss')) } catch { }
            } else {
                Show-Toast '读取环境状态失败' 'fail'; Set-Text $ui.StatusText '检测失败'
            }
        }
        return
    }
    if ($job.Kind -eq 'launch') {
        if ($code -eq 0) { Show-Toast "$(if ($job.App -eq 'claude') { 'Claude' } else { 'Codex' }) 已启动，地区策略与分流已生效" 'ok'; Start-StatusRefresh 600 -Quiet }
        else {
            $reason = switch ($code) { 2 { '体检存在阻断项。' } 3 { '地区变化或重启操作尚未确认。' } 4 { '应用未能启动，请查看日志。' } default { '启动器返回异常状态。' } }
            Show-Message '启动未完成' "$reason`n`n最近记录：`n$tail"
        }
        return
    }
    if ($job.Kind -eq 'route-test') {
        $hadResult = $false
        if ($job.StatusFile -and (Test-Path $job.StatusFile)) {
            try {
                $result = [IO.File]::ReadAllText($job.StatusFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
                if ($script:Status) { $script:Status.routing.LastTest = $result; Apply-Network $script:Status }
                Show-Toast $(if ($result.Ok) { '分流验证通过：Kimi 直连，Claude 走代理' } else { '分流已测试，但结果不完全符合预期' }) $(if ($result.Ok) { 'ok' } else { 'warn' })
                $hadResult = $true
            } catch { }
            Remove-Item $job.StatusFile -Force -ErrorAction SilentlyContinue
        }
        if ($code -ne 0 -and -not $hadResult) { Show-Message '分流测试未完成' "返回代码 $code`n`n$tail" }
        Start-StatusRefresh 600 -Quiet; return
    }
    if ($job.Kind -eq 'github-test') {
        if ($job.StatusFile -and (Test-Path $job.StatusFile)) {
            try {
                $result = [IO.File]::ReadAllText($job.StatusFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
                if ($script:Status) { $script:Status.github.LastTest = $result; $script:Status.github.SshOptimized = $true; Apply-Network $script:Status }
                Show-Toast $(if ($result.Ok) { "GitHub 已优化 · HTTPS $($result.HttpsMs) ms · SSH $($result.SshMs) ms" } else { 'GitHub 测试未完全通过，请查看状态' }) $(if ($result.Ok) { 'ok' } else { 'warn' })
            } catch { }
            Remove-Item $job.StatusFile -Force -ErrorAction SilentlyContinue
        }
        if ($code -ne 0 -and -not $job.StatusFile) { Show-Message 'GitHub 测试未完成' "返回代码 $code`n`n$tail" }
        Start-StatusRefresh 600 -Quiet; return
    }
    $labels = @{ align = '系统对齐'; restore = '恢复系统'; 'lock-install' = '网络锁'; 'lock-remove' = '移除网络锁'; 'trust-region' = '记录可信地区'; 'trust-ip' = '记录可信地区'; 'route-enable' = '智能分流'; 'route-disable' = '关闭分流'; 'route-add' = '添加域名'; 'route-remove' = '移除域名'; 'proxy-save' = '保存代理端口'; 'github-restore' = '恢复 GitHub 配置' }
    $name = $labels[$job.App]
    if ($code -eq 0) { Show-Toast "$name 已完成" 'ok'; Start-StatusRefresh 600 -Quiet }
    else { Show-Message "$name 未完成" "返回代码 $code。`n`n最近记录：`n$tail" }
}
$script:Timer.Add_Tick({ if ($script:Job) { Complete-Job } }); $script:Timer.Start()

$eventNames = @{ 'launch-ok' = '启动成功'; 'launch-blocked' = '启动被拦截'; 'launch-failed' = '启动失败'; 'launch-abort-region' = '地区变化中止'; 'launch-not-detected' = '未检测到窗口'; doctor = '环境体检'; align = '系统对齐'; restore = '恢复系统'; 'lock-install' = '安装网络锁'; 'lock-remove' = '移除网络锁'; 'trust-region' = '记录可信地区'; 'route-enable' = '启用智能分流'; 'route-disable' = '关闭智能分流'; 'route-add' = '添加直连域名'; 'route-remove' = '移除直连域名'; 'route-test' = '分流自检'; 'proxy-save' = '保存代理端口'; 'proxy-failover-switch' = '代理自动切换'; 'proxy-failover-recover' = '代理恢复'; 'proxy-failover-direct' = '直连兜底'; 'proxy-failover-repair' = '分流修复'; 'proxy-failover-restore' = '恢复代理配置'; 'proxy-failover-warn' = '代理容错提醒'; 'proxy-failover-error' = '代理容错错误'; 'proxy-watch-install' = '安装自动巡检'; 'proxy-watch-remove' = '移除自动巡检'; 'relay-start' = '容错转发启动'; 'relay-stop' = '容错转发停止'; 'relay-error' = '容错转发错误'; 'kill-switch-start' = '启动断线守护'; 'kill-switch-startup-failover' = '开机代理容错'; 'kill-switch-stop' = '停止断线守护'; 'kill-switch-kill' = '断线切断应用'; 'kill-switch-failover' = '断线触发切换'; 'kill-switch-install' = '安装断线守护'; 'kill-switch-remove' = '移除断线守护'; 'github-optimize' = 'GitHub 一键优化'; 'github-test' = 'GitHub 链路测试'; 'github-restore' = '恢复 GitHub 配置'; activate = '激活应用'; fatal = '错误' }
$logKeyNames = @{ app = '应用'; ip = 'IP'; timezone = '时区'; country = '国家'; region = '地区'; domain = '域名'; domains = '域名数'; proxy = '代理'; from = '原代理'; to = '新代理'; tool = '工具'; mode = '模式'; reason = '原因'; message = '信息'; failures = '失败项'; count = '数量'; version = '版本'; ok = '结果'; error = '错误'; kimi = 'Kimi'; claude = 'Claude'; httpsMs = 'HTTPS ms'; sshMs = 'SSH ms'; sshRoute = 'SSH 通道' }
function Format-LogDetail($Entry) {
    $parts = @()
    foreach ($key in @('app', 'ip', 'country', 'region', 'tool', 'from', 'to', 'mode', 'reason', 'domain', 'domains', 'proxy', 'failures', 'count', 'message', 'version', 'ok', 'kimi', 'claude', 'httpsMs', 'sshMs', 'sshRoute', 'error')) {
        $value = $Entry.$key; if ($null -eq $value -or "$value" -eq '') { continue }
        if ($value -is [array]) { $value = $value -join ' / ' }
        if ($key -eq 'app') { if ($value -eq 'claude') { $value = 'Claude' } elseif ($value -eq 'codex') { $value = 'Codex' } }
        $label = if ($logKeyNames.ContainsKey($key)) { $logKeyNames[$key] } else { $key }
        $parts += "$label $value"
    }
    return $parts -join '   ·   '
}
function Refresh-Logs {
    $rows = New-Object System.Collections.ArrayList
    if (Test-Path $LogPath) {
        try {
            $take = @([IO.File]::ReadAllLines($LogPath, [Text.Encoding]::UTF8) | Select-Object -Last 120); [array]::Reverse($take)
            foreach ($line in $take) {
                if (-not $line.Trim()) { continue }
                try {
                    $entry = $line | ConvertFrom-Json
                    $tone = switch -Wildcard ($entry.event) { 'launch-ok' { '#399A7B' } 'route-enable' { '#399A7B' } 'launch-*' { '#D36F82' } fatal { '#D36F82' } 'route-*' { '#7462CD' } 'lock-*' { '#8B70C9' } default { '#888091' } }
                    [void]$rows.Add([pscustomobject]@{ Time = [datetime]::Parse($entry.ts).ToString('MM-dd HH:mm:ss'); Action = $(if ($eventNames.ContainsKey($entry.event)) { $eventNames[$entry.event] } else { $entry.event }); Detail = Format-LogDetail $entry; Tone = $tone })
                } catch { }
            }
        } catch { }
    }
    if ($rows.Count -eq 0) { [void]$rows.Add([pscustomobject]@{ Time = ''; Action = '暂无记录'; Detail = '完成一次体检或启动后，这里会出现记录'; Tone = '#AAA3B0' }) }
    $ui.LogList.ItemsSource = $rows
}

function Invoke-LaunchFlow([string]$Key) {
    if ($script:Job -and -not $script:Job.Quiet) { return }
    $status = $script:Status; if (-not $status) { Show-Toast '还在读取环境状态，请稍候' 'warn'; return }
    $app = $status.apps.$Key; $name = if ($Key -eq 'claude') { 'Claude' } else { 'Codex' }
    if (-not $app.installed) { Show-Message "找不到 $name" '请确认 Microsoft Store 版本已经安装。'; return }
    $blocking = @($app.checks | Where-Object { $_.status -eq 'FAIL' -and $_.name -ne '地区一致' })
    if ($blocking.Count -gt 0) {
        $lines = @($blocking | ForEach-Object { "· $($_.name)：$($_.detail)" })
        Show-Confirm -Title "$name 的体检未通过" -Message "以下项目需要先处理：`n`n$($lines -join "`n")" -OkText '查看体检报告' -OnOk { Show-Page 'doctor' }; return
    }
    $needClose = [int]$app.running -gt 0; $needRegion = [bool]$app.regionChanged
    if ($needClose -and $needRegion) {
        Show-Confirm -Title "$name 需要重启并确认地区" -Message "当前实例需要重启才能更新参数。`n`n出口地区变为 $($status.ip.region), $($status.ip.country)，确认切换后继续。" -OkText '确认并重启' -OnOk ({ Start-Launch $Key -CloseRunning -AcceptNewRegion }.GetNewClosure()); return
    }
    if ($needClose) { Show-Confirm -Title "$name 正在运行" -Message '只有重启后，新的代理、地区策略和分流参数才会生效。是否关闭当前实例并重启？' -OkText '关闭并重启' -OnOk ({ Start-Launch $Key -CloseRunning }.GetNewClosure()); return }
    if ($needRegion) { Show-Confirm -Title '出口地区已变化' -Message "本次出口为 $($status.ip.region), $($status.ip.country)（$($status.ip.ip)）。`n`n同地区换 IP 不会弹出此确认；只有跨国家或州/省才需要确认。" -OkText '接受新地区并启动' -OnOk ({ Start-Launch $Key -AcceptNewRegion }.GetNewClosure()); return }
    Start-Launch $Key
}
$ui.BtnClaude.Add_Click({ Invoke-LaunchFlow 'claude' }); $ui.BtnCodex.Add_Click({ Invoke-LaunchFlow 'codex' })
$ui.BtnClaudeDoctor.Add_Click({ Show-Page 'doctor' }); $ui.BtnCodexDoctor.Add_Click({ Show-Page 'doctor' })
$ui.BtnRefreshHome.Add_Click({ Start-StatusRefresh 0 }); $ui.BtnDoctor.Add_Click({ Start-StatusRefresh 0 }); $ui.BtnDoctorPage.Add_Click({ Start-StatusRefresh 0 }); $ui.BtnNetworkRefresh.Add_Click({ Start-StatusRefresh 0 })
$ui.BtnNetwork.Add_Click({ Show-Page 'network' }); $ui.BtnLogs.Add_Click({ Show-Page 'log' }); $ui.BtnRefreshLogs.Add_Click({ Refresh-Logs })
$ui.BtnAlign2.Add_Click({ Show-Confirm -Title '对齐系统设置' -Message "将把系统时区设为 Pacific Standard Time、区域设为 en-US、国家设为美国。`n`n需要管理员权限，原设置会自动备份。" -OkText '开始对齐' -OnOk { Start-Action align '正在对齐系统…' -Elevated } })
$ui.BtnRestore2.Add_Click({ Show-Confirm -Title '恢复系统原设置' -Message '将时区、区域和国家恢复为首次对齐前的备份值。' -OkText '恢复' -OnOk { Start-Action restore '正在恢复…' -Elevated } })
$ui.BtnTrust2.Add_Click({ Show-Confirm -Title '记录当前可信地区' -Message "将当前国家与州/省设为 Claude 和 Codex 的可信地区。`n`n之后同地区换 IP 不再要求确认。" -OkText '记录当前地区' -OnOk { Start-Action trust-region '正在记录地区…' } })
$ui.BtnLockInstall.Add_Click({
    $installed = $script:Status -and [int]$script:Status.firewall.rules -gt 0
    Show-Confirm -Title $(if ($installed) { '重新应用网络锁' } else { '启用可选网络锁' }) -Message "只允许 Claude 与 Codex 访问本机回环，其余出站全部阻断。`n`n副作用：无法自动更新，语音和视频通话可能不可用。" -OkText $(if ($installed) { '重新应用' } else { '启用' }) -OnOk { Start-Action lock-install '正在应用网络锁…' -Elevated }
})
$ui.BtnLockRemove.Add_Click({
    if (-not $script:Status -or [int]$script:Status.firewall.rules -eq 0) { Show-Toast '当前没有安装网络锁'; return }
    Show-Confirm -Title '移除网络锁' -Message '移除后应用可以直连更新与遥测。' -OkText '移除' -OnOk { Start-Action lock-remove '正在移除…' -Elevated }
})
$ui.BtnRouteToggle.Add_Click({
    if (-not $script:Status) { return }
    if ($script:Status.routing.Enabled) { Show-Confirm -Title '关闭智能分流' -Message "将恢复启用前的绕过列表和 NO_PROXY。`n`n不会关闭代理客户端，也不会改变当前代理端口。" -OkText '关闭分流' -OnOk { Start-Action route-disable '正在恢复绕过规则…' } }
    else { Start-Action route-enable '正在启用智能分流…' }
})
$ui.BtnRouteTest.Add_Click({
    if (-not $script:Status.routing.Enabled) { Show-Toast '请先启用智能分流' 'warn'; return }
    $file = Join-Path $env:TEMP ('aiguard-route-' + [guid]::NewGuid().ToString('N') + '.json')
    Start-Action route-test '正在真实测试 Kimi / Claude…' -Kind route-test -StatusFile $file -ExtraArgs "-StatusFile `"$file`""
})
$ui.BtnRouteDirect.Add_Click({ $script:RouteView = 'direct'; if ($script:Status) { Apply-RouteList $script:Status.routing } })
$ui.BtnRouteProxy.Add_Click({ $script:RouteView = 'proxy'; if ($script:Status) { Apply-RouteList $script:Status.routing } })
$ui.BtnDomainAdd.Add_Click({
    $domain = $ui.DomainInput.Text.Trim().ToLowerInvariant()
    if (-not $domain) { Show-Toast '先输入一个域名，例如 example.com' 'warn'; return }
    if ($domain.Contains(' ') -or $domain.Contains('/')) { Show-Toast '只填写域名，不要带路径或空格' 'warn'; return }
    Start-Action route-add '正在添加直连域名…' -ExtraArgs "-Domain `"$domain`""
    $ui.DomainInput.Clear()
})
$ui.BtnDomainRemove.Add_Click({
    $selected = $ui.RouteList.SelectedItem
    if (-not $selected) { Show-Toast '先在名单里选中一个自定义域名' 'warn'; return }
    if (-not $selected.IsCustom) { Show-Toast '这是内置域名，可在 config.json 中调整' 'warn'; return }
    Show-Confirm -Title '移除直连域名' -Message "移除 $($selected.Domain) 后，该域名及其子域名会重新走代理。" -OkText '移除' -OnOk ({ Start-Action route-remove '正在移除域名…' -ExtraArgs "-Domain `"$($selected.Domain)`"" }.GetNewClosure())
})
$ui.BtnProxySave.Add_Click({
    $port = 0
    if (-not [int]::TryParse($ui.ProxyPortInput.Text, [ref]$port) -or $port -lt 1 -or $port -gt 65535) { Show-Toast '请输入 1–65535 的有效端口' 'warn'; return }
    Show-Confirm -Title '手动指定 HTTP 代理端口' -Message "将使用 http://127.0.0.1:$port，并同步到系统代理、应用启动参数和用户代理环境变量。`n`n一般情况下无需手动填写：自动容错会探测本机代理并在失效时自动切换。" -OkText '保存端口' -OnOk ({ Start-Action proxy-save '正在保存端口…' -ExtraArgs "-ProxyUrl `"http://127.0.0.1:$port`"" }.GetNewClosure())
})
function Start-GithubTestAction([string]$Action, [string]$Label) {
    $file = Join-Path $env:TEMP ('aiguard-github-' + [guid]::NewGuid().ToString('N') + '.json')
    Start-Action $Action $Label -Kind github-test -StatusFile $file -ExtraArgs "-StatusFile `"$file`""
}
$ui.BtnGithubOptimize.Add_Click({ Show-Confirm -Title '一键优化 GitHub' -Message "将 Git 全局 HTTPS 代理设为当前可用代理地址，SSH 改为 ssh.github.com:443 并通过当前代理。`n`n原 Git 配置值与 SSH config 会备份，可随时恢复。" -OkText '开始优化' -OnOk { Start-GithubTestAction github-optimize '正在优化并实测 GitHub…' } })
$ui.BtnGithubHome.Add_Click({ $ui.BtnGithubOptimize.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent))) })
$ui.BtnGithubTest.Add_Click({ Start-GithubTestAction github-test '正在测试 GitHub HTTPS / SSH…' })
$ui.BtnGithubRestore.Add_Click({
    if (-not $script:Status.github.BackupExists) { Show-Toast '还没有可恢复的 GitHub 配置备份' 'warn'; return }
    Show-Confirm -Title '恢复 GitHub 原配置' -Message '将恢复优化前的 Git 全局配置值与 SSH config。智能分流与代理容错本身不受影响。' -OkText '恢复原配置' -OnOk { Start-Action github-restore '正在恢复 GitHub 配置…' }
})
$ui.BtnOpenVeee.Add_Click({
    try {
        $process = Get-Process -Name Veee -ErrorAction SilentlyContinue | Where-Object Path | Select-Object -First 1
        if ($process) { Start-Process $process.Path }
        else {
            $app = Get-StartApps | Where-Object Name -match '^Veee' | Select-Object -First 1
            if ($app) { Start-Process "shell:AppsFolder\$($app.AppID)" } else { Show-Toast '没有找到 Veee，请先启动或安装' 'warn' }
        }
    } catch { Show-Toast '无法打开 Veee' 'fail' }
})
$ui.BtnOpenConfig.Add_Click({ try { Start-Process notepad.exe $ConfigPath } catch { Start-Process explorer.exe "/select,`"$ConfigPath`"" } })
$ui.BtnOpenFolder.Add_Click({ Start-Process explorer.exe $RootDir }); $ui.BtnOpenLogDir.Add_Click({ Start-Process explorer.exe (Join-Path $RootDir 'logs') })
$win.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Escape' -and $ui.Overlay.Visibility -eq 'Visible') { Hide-Overlay } })
$ui.DomainInput.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { $ui.BtnDomainAdd.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent))) } })

$autoTimer = New-Object System.Windows.Threading.DispatcherTimer; $autoTimer.Interval = [TimeSpan]::FromSeconds(300)
$autoTimer.Add_Tick({ if (-not $script:Job -and -not $script:Busy) { Start-StatusRefresh 240 -Quiet } }); $autoTimer.Start()
$win.Add_Activated({
    if (-not $script:Booted -or $script:Job -or $script:Busy) { return }
    $stale = $true
    if ($script:Status) { try { $stale = ((Get-Date) - [datetime]::Parse($script:Status.generatedAt)).TotalSeconds -gt 120 } catch { } }
    if ($stale) { Start-StatusRefresh 30 -Quiet }
})
$win.Add_Loaded({
    Show-Page $StartPage; Fade-In $ui.WindowRoot 320
    if ($SyncStatus -or $CaptureTo) {
        Set-Busy $true '正在检测环境…'
        $file = Join-Path $env:TEMP ('aiguard-capture-' + [guid]::NewGuid().ToString('N') + '.json')
        $args = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Action status -StatusFile "{1}" -NonInteractive -MaxAge {2} -EnsureProxy' -f $Launcher, $file, $(if ($SyncStatus) { 0 } else { 45 })
        [void](Start-Process powershell.exe -ArgumentList $args -WindowStyle Hidden -PassThru -Wait)
        if (Test-Path $file) {
            try {
                $captured = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) | ConvertFrom-Json
                Apply-Status $captured
                if ($SyncStatus) { Save-StatusSnapshot $captured }
            } catch { Trace $_.Exception.ToString() }
            Remove-Item $file -Force -ErrorAction SilentlyContinue
        }
        Set-Busy $false; if ($script:Status) { Apply-Header $script:Status }
    } else {
        $snapshot = Load-StatusSnapshot
        if ($snapshot) {
            Apply-Status $snapshot
            $fresh = $false
            try { $fresh = ((Get-Date) - [datetime]::Parse($snapshot.generatedAt)).TotalSeconds -lt 60 } catch { }
            Trace ("snapshot applied (fresh=$fresh)")
            if (-not $fresh) { Start-StatusRefresh 45 -Quiet }
        } else {
            Trace 'no snapshot, full refresh'
            Start-StatusRefresh 45
        }
    }
    $script:Booted = $true
})
if ($CaptureTo) {
    $win.Show(); Pump 700
    $win.Dispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::ApplicationIdle, [action]{}); Pump 200
    $bitmap = New-Object System.Windows.Media.Imaging.RenderTargetBitmap([int]$ui.WindowRoot.ActualWidth, [int]$ui.WindowRoot.ActualHeight, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($ui.WindowRoot)
    $encoder = New-Object System.Windows.Media.Imaging.PngBitmapEncoder; $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream = [IO.File]::Create($CaptureTo); $encoder.Save($stream); $stream.Close(); $win.Close(); return
}
[void]$win.Show()
[System.Windows.Threading.Dispatcher]::Run()
