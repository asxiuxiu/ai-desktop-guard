# macOS 使用与实现说明

当前版本已经原生支持 macOS，与 Windows 共用 Electron + React + TypeScript 代码库。旧版 WPF / PowerShell 仅保留在 `legacy/windows`，不再参与运行。

## 已实现的系统能力

- 从 `/Applications` 和 `~/Applications` 查找 Claude、Codex；Codex 同时识别 `Codex.app` 与 `ChatGPT.app`。
- 读取应用包版本和主进程，正常退出后通过 `open -na <App> --args ...` 注入代理、WebRTC、QUIC、DNS 与语言参数。
- 通过默认路由对应的网络服务读取和设置 PAC、HTTP / HTTPS 代理及绕过域名。
- PAC 与固定端口容错转发器只绑定 `127.0.0.1`，不开放给局域网。
- 使用 `launchctl setenv` 维护当前用户会话的代理变量；新启动的图形应用可继承这些值。
- 使用系统 `curl` 探测出口 IP、DNS 和网络时间，使用 `lsof` 审计受保护应用的非回环 TCP 连接。
- 通过独立后台进程维持 PAC、转发与断线守护，桌面窗口退出后仍可继续运行。

## 时区与区域

「防护设置 → 备份并对齐系统」先保存原设置（包括自动时区开关），再执行：

```bash
assets/bin/tm-autotz off
defaults write /Library/Preferences/com.apple.timezone.auto Active -bool false
/usr/sbin/systemsetup -settimezone America/Los_Angeles
defaults write -g AppleLocale -string en_US
defaults write -g AppleLanguages -array en-US
```

macOS 的自动时区由 `timed` 维护，不能只改 `/Library/Preferences/com.apple.timezone.auto`；该开关的真实状态通过 CoreTime 的 `TMIsAutomaticTimeZoneEnabled` 查询，并由 `TMSetAutomaticTimeZoneEnabled` 修改，持久化在 `/var/db/timed/Library/Preferences/com.apple.timed.plist`。应用内置的 `tm-autotz` 本地工具在管理员授权下调用该接口关闭自动时区，否则 `timed` 会在约 20 分钟内依据定位把时区改回原值。

修改完成后会重新读取 `/etc/localtime` 与 `TMIsAutomaticTimeZoneEnabled()`，确认时区与自动时区状态确实生效。时区修改会通过 `osascript` 请求管理员授权。区域与语言变更可能需要重新登录才能完整生效。点击「恢复原设置」会恢复时区、区域以及自动时区开关。

## 网络防护方式

macOS 的 PF 防火墙不能按应用可执行文件路径匹配，因此本版本使用两层机制：

1. 后台持续检查代理端口与隧道，连续失败时退出 Claude / Codex，防止继续直连。
2. 「macOS 直连审计」通过 `lsof -nP -iTCP` 检查已建立的非回环 TCP 连接。

直连审计是事后检查，断线切断才是自动保护。需要事前按应用阻断时，可在系统中另外使用 LuLu 或 Little Snitch，但本应用不会静默修改它们的规则。

## 构建

```bash
pnpm install --frozen-lockfile
pnpm package:mac
```

输出位于 `release/`，包含 Intel (`x64`) 与 Apple Silicon (`arm64`) 的 DMG 和 ZIP。默认不签名；首次打开本地未签名应用时，macOS 可能要求在系统设置中允许运行。正式分发应配置 Developer ID 签名与公证。

应用顶栏的「检查更新」会从 GitHub Release 下载匹配当前芯片的 DMG，核对发布元数据中的 SHA-512 后打开安装镜像。替换 Applications 中的旧应用即完成升级。

开发自检：

```bash
pnpm typecheck
pnpm test
pnpm build
pnpm test:e2e
```

窗口测试使用临时配置和模拟状态。真实网络验证只执行读取与探测；启用分流、对齐系统等写操作需要用户在页面中明确确认。
