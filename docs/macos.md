# macOS 移植说明

现版本在 macOS 上无法运行，原因是技术栈而非打包方式。下面把每一项能力拆开，说明 Windows 上是什么实现、macOS 上对应什么、哪些没有等价物。

## 一、为什么跑不了

| 模块 | 现版本实现 | macOS |
| --- | --- | --- |
| 界面 | WPF（`app/ui.xaml` + `app/GuardApp.ps1`） | 无 WPF 运行时 |
| 启动应用 | `IApplicationActivationManager` + MSIX `AppId` | 无 MSIX 激活模型 |
| 网络锁 | Windows 防火墙 `New-NetFirewallRule`，按可执行文件路径阻断 | 无按进程的防火墙 |
| 系统时区 | 注册表 `TimeZoneInformation` / `Set-TimeZone` | 有对应物，但权限要求不同 |
| 系统区域 | `Set-WinSystemLocale` / `Set-WinHomeLocation`（GeoId） | 只有 `AppleLocale`，无 GeoId 概念 |
| 单实例检查 | 进程枚举 + 窗口句柄 | 有对应物 |

## 二、逐项对应

### 1. 带代理参数启动

Claude Desktop 的 macOS 版是 Electron，Chromium 参数同样有效：

```bash
open -na "Claude" --args \
  --proxy-server=http://127.0.0.1:15236 \
  --force-webrtc-ip-handling-policy=disable_non_proxied_udp \
  --disable-quic \
  --disable-background-networking \
  --dns-prefetch-disable \
  --no-pings \
  --lang=en-US
```

`-n` 表示新开实例，`--args` 后面的参数直传给 Chromium。Codex 的 macOS 版结构不同，参数是否被接受需要在 Mac 上实测（用 `ps -o command= -p <pid>` 看实际命令行）。

注意：`--proxy-server` 只覆盖 Chromium 网络栈。如果应用有独立的原生辅助进程（更新器、崩溃上报），仍可能绕过代理。

### 2. 出口 IP / 时钟 / DNS 体检

`curl` 在 macOS 上自带，这部分逻辑可以原样照搬：ipinfo、ip-api、Scamalytics、Cloudflare 的 `cdn-cgi/trace`。时钟偏差用响应头 `Date` 对比本机 UTC，同样可搬。

### 3. 可信地区

就是本地记录 + 比对，无平台差异。按“国家 + 州/省”保存，例如 `US|California`；同地区换 IP 自动允许，跨地区才确认。把 `state/state.json` 换成 `~/Library/Application Support/AIGuard/state.json` 即可。

### 4. 时区对齐

```bash
sudo systemsetup -settimezone America/Los_Angeles
```

需要管理员密码。还原同样用 `systemsetup -settimezone`，备份写进 `system-backup.json` 的逻辑不变。

### 5. 区域

macOS 只有语言/区域格式，没有 GeoId：

```bash
defaults write -g AppleLocale -string en_US
defaults write -g AppleLanguages -array en-US
```

改完要重新登录才全量生效，而且会影响整个用户界面语言 —— 比 Windows 版的副作用更明显，建议默认关闭，只做提醒。

### 6. 网络锁：没有等价物

这是移植的最大障碍。

- **PF**（`/etc/pf.conf`）能按 `user` 或端口匹配，但不能按可执行文件路径匹配。要把 Claude 放到独立用户下运行（`sudo -u aiguard open ...`），但 GUI 应用跨用户启动的体验很差，且 `~/Library` 权限会出问题。
- **LuLu / Little Snitch** 是 per-app 防火墙，能实现同样的效果，但都需要用户手动装、手动确认规则，无法由脚本静默完成。

推荐的降级方案：**启动后审计**。

```bash
# 启动 30 秒后检查是否存在非代理连接
lsof -nP -iTCP -a -p "$(pgrep -f 'Claude.app/Contents/MacOS/Claude')" \
  | awk 'NR>1 && $9 !~ /127\.0\.0\.1|\[::1\]/'
```

有输出就说明有直连，报警并可选自动退出应用。这比 PF 规则可靠，也不会误伤语音功能，代价是「事后发现」而不是「事前阻断」。

### 7. 单实例

```bash
pgrep -f "Claude.app/Contents/MacOS/Claude"
```

关闭用 `osascript -e 'quit app "Claude"'`，比 `kill` 干净（会走正常的退出流程，保存会话）。

## 三、推荐路线

1. **先做 CLI**：`bash` + `jq`，把体检、启动、时区对齐、可信地区、智能分流和直连审计做完。无编译依赖，拷过去就能跑，也方便你在 Mac 上直接验证。macOS 可用 `networksetup -setproxybypassdomains` 管理系统绕过域名，或用 `scutil --proxy` 检查实际结果。
2. **再包 UI**：SwiftUI（原生，需 Xcode）或 Tauri（保留 Web 技术栈，`ui.xaml` 的布局逻辑可以翻译成 HTML/CSS）。
3. **网络锁降级为审计**，不要强行用 PF 模拟 Windows 行为。

## 四、可以复用的部分

- `config.json` 的结构（期望国家、时区、启动参数、地区策略、直连域名）
- 体检项的判定逻辑与阈值（`maxSkewSeconds`、`maxFraudScore`、`blockOnChange`）
- 日志格式（`guard.jsonl`，一行一条 JSON）
- UI 的信息架构与配色

不能复用的是全部 Windows API 调用。
