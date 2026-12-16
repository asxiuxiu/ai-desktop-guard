# AI 环境守卫 · 代理容错 / Claude / Codex

一个 Windows 桌面应用，把 **多代理自动容错**、**Veee 智能分流**、**Claude 桌面端** 和 **Codex 桌面端**（Microsoft Store / MSIX 版本）的环境管理整合到一个入口。

界面是浅色扁平卡片风格，包含启动台、智能分流、环境体检、防护设置和运行日志五个页面。桌面只需要一个「AI 环境守卫」图标。

> 没有任何工具能 100% 保证不封号。本应用管理的是可控的环境因素，降低出口跨地区跳变、时区/地区不一致、WebRTC/DNS 泄露、旧实例未应用代理参数等风险。支付渠道、账号共用和服务商规则仍需自行控制。

## 平台支持

| 平台 | 状态 |
| --- | --- |
| Windows 10 / 11（x64） | 完整支持，本仓库就是这一版 |
| macOS | 不能直接运行：WPF、PowerShell、Windows 防火墙、MSIX 激活和注册表均为 Windows 专有实现 |
| Linux | 不支持 |

macOS 移植分析见 [`docs/macos.md`](docs/macos.md)。

## 一、打开应用

双击桌面上的 **「AI 环境守卫」**，开始菜单里也有同一个入口。

打开后会立即显示上次检测的状态快照（`state\last-status.json`），再在后台静默刷新，不会整屏锁住界面。刷新期间仍可直接点击启动 Claude / Codex 或其他操作，后台检测会被自动取消并让位。标题栏可拖动，右上角是最小化到右下角通知区域与关闭；最小化后窗口会从任务栏收起，单击托盘图标恢复，右键托盘菜单可以重新打开或退出。点击关闭会先询问：默认「最小化到托盘」，也可选择「退出程序」；关闭主窗口不会停止 Veee、断线守护，也不会撤销已经生效的分流。

应用同时只允许运行一个窗口：重复双击桌面图标或快捷方式不会打开第二个实例，而是直接唤回并激活已运行的窗口（窗口在托盘时也会恢复显示）。

| 页面 | 作用 |
| --- | --- |
| **启动台** | 启动/重启 Claude 与 Codex，查看代理、出口地区、智能分流和 DNS 状态 |
| **智能分流** | 管理 Veee HTTP 端口、国内服务直连名单，执行真实分流测试 |
| **环境体检** | 分别查看两个应用的逐项检查，区分通过、提醒与阻断 |
| **防护设置** | 可选网络锁、系统一致性、可信地区及高级配置入口 |
| **运行日志** | 查看体检、启动、端口修改和分流变更的审计记录 |

## 二、Veee 智能分流

当前默认配置：

- HTTP：`http://127.0.0.1:15236`
- SOCKS5：`socks5://127.0.0.1:15235`
- Kimi、月之暗面及常见国内服务：**DIRECT 直连**
- Claude、Codex 和其他未命中域名：**走 Veee**

当前精选规则包含 **2,089 个国内域名、3,518 个海外域名、48 个国内后缀**，加上核心与自定义规则后，界面按实际总数展示。覆盖国内主要互联网、云计算、AI、游戏、影音、电商、出行、金融和运营商服务，以及常见海外 AI、开发、社交和影音服务。

规则参考 Loyalsoldier/v2ray-rules-dat、v2fly/domain-list-community 和 MetaCubeX/meta-rules-dat，经过交叉校验与子域名去重，不是随意手写的网站清单。详细来源、筛选方法和路由优先级见 [`rules/SOURCES.md`](rules/SOURCES.md)。界面可切换「国内直连 / 海外代理」名单；海外规则优先，其他未命中域名默认走 Veee。

### 日常使用

1. 打开「智能分流」，确认 Veee 已连接。
2. 点「启用智能分流」。首次启用会备份原来的 Windows 绕过列表和用户级 `NO_PROXY`。
3. 点「测试分流」，应用会真实请求 `www.kimi.com`、`www.baidu.com` 与 `claude.ai`：
   - Kimi、百度应为 `DIRECT`，HTTP 200 表示请求成功。
   - Claude 应为 `PROXY`；HTTP 403 也可能是服务自身的访问策略，只要传输成功且路由为 PROXY，分流检查就符合预期。
4. 添加自定义直连域名时只填 `example.com`，不要带协议或路径；选中自定义域名后可以移除。核心名单在 `config.json`，完整精选名单在 `rules\` 中调整。
5. Veee 改端口后，在「Veee 端口」输入新的 HTTP 端口并保存。保存会同步到 `config.json`、系统代理、应用启动参数和用户级代理环境变量。

### 实现方式与边界

完整规则由本机 **PAC（代理自动配置）**执行，并同步用户级 `NO_PROXY`。PAC 携带完整国内外名单；`NO_PROXY` 只写本机地址、核心直连域名（含 `api.kimi.com` 等）、自定义域名和国内后缀，作为命令行工具的兜底，避免接近 Windows 环境变量长度上限。核心域名与后缀同时写入 Windows `ProxyOverride` 和应用启动参数作为兜底。完整名单不直接塞进注册表，避免 WinINet 对超长绕过字符串的容量限制。

- PAC 服务只监听 `127.0.0.1:15238`，仅提供 `proxy.pac` 与健康检查，**不转发网络流量、不需要管理员权限、不向局域网开放**。
- 对遵循 Windows 系统代理或 `NO_PROXY` 的应用有效；硬编码其他代理或忽略系统代理的软件不受控制。
- 如果检测到其他 PAC 自动配置，界面会提醒；启用本工具时会备份原 PAC 地址。
- 点「关闭智能分流」会恢复原绕过列表、原 PAC 设置与 `NO_PROXY`，停止本机 PAC 服务，**不会关闭 Veee，也不会改掉当前代理端口**。
- 如果 Veee 或别的软件重写了系统规则，或 PAC 服务退出，页面会显示异常，可一键修复。

运行时备份在 `state\routing-backup.json`，测试结果在 `state\route-test.json`。

### GitHub 一键优化

启动台和「智能分流」页都提供 GitHub 优化入口。优化会同时处理 HTTPS 与 SSH，而不是只改一个 Git 代理：

- Git 全局 `http.proxy` / `https.proxy` 固定为当前 Veee HTTP 地址。
- SSH 使用 `ssh.github.com:443`，通过 Git for Windows 自带的 `connect.exe` 连接 Veee，避免直连 `github.com:22` 的慢速或不稳定链路。
- 保留现有 SSH 密钥，增加连接超时和保活设置。
- 启用 Git 协议 v2；`http.lowSpeedLimit=1000` 与 `http.lowSpeedTime=30` 用于避免传输长时间卡死，不是虚标带宽的“加速参数”。
- 不关闭证书校验，不改 hosts，不使用来源不明的 GitHub 镜像。

「一键优化」完成后会真实执行 HTTPS `git ls-remote` 和 SSH 认证，并显示各自耗时。原 Git 配置值与 `~/.ssh/config` 备份到 `state\github-backup.json`；点「恢复原配置」可还原。修改 Veee 端口时，已经启用的 GitHub 优化会自动同步并重新测试。

GitHub 状态与测试位于 `state\github-test.json`。SSH 返回“successfully authenticated, but GitHub does not provide shell access”是成功，GitHub 本身不提供交互 shell。

## 三、代理自动容错（不绑定 Veee 或端口）

不写死代理软件和端口：每次巡检都会动态发现本机回环代理候选，包括当前 `config.json`、用户环境变量、Windows 系统代理、Clash Verge 配置中的 `mixed-port/port`、代理类进程当前监听的端口，以及此前自动发现并缓存的端点；已知候选都不可用时，会再探测其他本机回环监听端口，换 VPN 工具或改端口无需手工改配置。

- 每个候选都通过 `curl.exe` 真实请求出口 IP 接口，校验国家/州省是否匹配可信地区（默认 `US` + `California`），避免把香港/其他地区节点误当后备。
- 当前代理健康且地区匹配时保持粘滞；需要切换时优先 `preferTools` 顺序（默认 `Veee`、`Clash Verge`），再按延迟排序。
- **Clash Verge 后备**：没有地区匹配的可用代理但 Clash 控制器可达时，通过命名管道 `\\.\pipe\verge-mihomo`（或 `external-controller`）在 `Proxy` 等选择组里挑选洛杉矶节点，测延迟后切换并复验出口地区；全部失败会恢复原节点。相关配置：`failover.clashAutoSelect`、`failover.clashRegionNodePattern`。
- **固定端口容错转发**：用户级 `HTTP_PROXY/HTTPS_PROXY/ALL_PROXY` 固定指向本机 `http://127.0.0.1:15239`（`failover.localProxyPort`），由独立后台进程 `modules\FailoverRelay.ps1` 监听；它按当前容错状态把连接转发给健康上游代理（Veee / Clash Verge），上游端口关闭或隧道握手失败时逐连接回落直连，并短暂屏蔽失效上游，避免已经在运行的 Kimi Code、终端和其他进程因端口切换或代理突然失效而断网。15 秒读写超时只用于握手阶段读取头部，隧道建立后即取消，SSE / WebSocket 等长连接可以长时间空闲而不会被切断；CONNECT 头部之后同包到达的数据也会原样转发，不会丢失。
- **全挂直连兜底**：所有候选都不可达/不符合地区时，关闭 WinINET 系统代理和 PAC、恢复 GitHub 优化前配置并清除指向本机回环的死 Git 代理；用户代理变量保持指向固定端口容错转发器（转发器未运行时才清空）。此时 Kimi Code（`api.kimi.com`、OpenCode 等）和国内服务可继续直连，守卫界面显示「直连兜底」。任一代理恢复后自动写回配置、系统代理/PAC、GitHub 优化并复验。
- 只接受 `http://127.0.0.1:*` / `localhost` 形式的本机 HTTP 代理，不把流量转发到外部设备。
- 触发时机：登录时通过 `HKCU\...\Run` 的 `AI-Desktop-Guard-ProxyStartup`（`bin\start-proxy-ensure.vbs`）立即执行一次代理容错；同时保留每 2 分钟运行一次的计划任务 `AI-Desktop-Guard-ProxyFailover`（经 `wscript.exe` 运行 `bin\start-proxy-ensure.vbs` 隐藏启动，无控制台闪窗）、守卫界面状态刷新（`-EnsureProxy`）、启动 Claude/Codex 前和环境体检前触发。
- 独立自启：`AI-Desktop-Guard-Relay`（`bin\start-relay.vbs`）在登录时启动固定端口容错转发器，不依赖主界面；断线守护启动时也会拉起转发器并触发一次代理巡检，每 30 秒兜底检查转发器存活。
- 状态与备份：`state\proxy-failover.json`（当前模式/候选实测/切换记录）、`state\proxy-failover-backup.json`（首次接管前的用户代理变量与系统代理备份）。`failover` 配置段可调整 `enabled`、`requireRegionMatch`、`allowRegionMismatch`、`probeTimeoutSec`、`watchIntervalMinutes`、`preferTools`、`extraCandidates` 等。

常用命令：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action proxy-ensure -NonInteractive   # 立即巡检并自动切换/兜底
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action proxy-status                    # 查看候选实测与当前状态
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action proxy-restore                   # 恢复首次接管前的代理配置
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action proxy-watch-install             # 安装自动巡检任务、登录自启和固定端口转发
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action proxy-watch-remove              # 移除自动巡检、登录自启与固定端口转发
```

### 断线自动切断（默认开启，防回落直连）

后台守护 `modules\ConnectionGuard.ps1` 会持续监控正在运行的 Claude / Codex 桌面端实际使用的代理：优先解析进程启动参数里的 `--proxy-server=http://127.0.0.1:<端口>`，否则使用当前自动容错选中的系统代理。

- **端口/进程消失**：每 0.6 秒检查 TCP 端口，连续 3 次失败（约 1.5 秒）立即结束对应桌面端进程树。
- **隧道存活探测**：每 2.5 秒经代理请求 `https://www.gstatic.com/generate_204`（连接超时 6 秒、总超时 9 秒，避免慢节点误判），连续 3 次失败才切断；当前自动容错进入「直连兜底」时直接判定为不可保护并切断。
- 只结束 Claude / Codex 桌面端（`WindowsApps\Claude_*pp\Claude.exe`、`WindowsApps\OpenAI.Codex_*pp\ChatGPT.exe` 及其后端 `codex.exe`），不会误伤 VS Code 扩展里的 `codex` 进程；切断后会在必要时触发代理切换，但不会自动重启应用。
- 登录自启：写入当前用户 `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` 的 `AI-Desktop-Guard-KillSwitch`（经 `bin\start-watchdog.vbs` 隐藏启动），不需要管理员权限。状态文件 `state\connection-guard.json` 记录心跳、监控端点、累计切断次数；守卫「防护设置」页会显示守护状态。
- 配置段 `connectionGuard` 可调整 `enabled`、`tcpFailureThreshold`、`probeTimeoutMs`、`probeConnectTimeoutMs`、`probeFailureThreshold` 等。
- 无管理员权限时采用进程切断；若需要内核级出站阻断，仍可在「防护设置」安装可选网络锁（防火墙规则，需要管理员）做双层保护。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action kill-switch-status           # 查看守护状态与监控的代理
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action kill-switch-install          # 安装登录自启并立即启动守护
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action kill-switch-remove           # 停止守护并移除登录自启
```

## 四、Claude / Codex 启动策略

点「启动」后会执行实时体检：

1. 代理端口与出口 IP。
2. IP 信誉、IP 类型、DNS 出口和时钟偏差。
3. **地区一致性**：按“国家 + 州/省”记录，例如 `US|California`。
4. 系统时区、区域、国家、单实例和应用版本。

### 不再锁定固定 IP

- 同一国家且同一州/省内换 IP：自动允许，不要求确认。
- 跨国家或跨州/省：显示新旧地区，确认后才启动。
- 旧版本只记录了国家时，先按国家兼容；下次成功启动后自动补充州/省。
- 「防护设置 → 记录当前地区」可以主动把当前地区设为两个应用的新基线。

如果应用已经运行，界面会明确提示需要重启。新启动不会修改已运行进程的启动参数，因此必须关闭旧实例再启动。

启动使用 MSIX 应用身份（`IApplicationActivationManager`），并注入：

```text
--proxy-server=http://127.0.0.1:15236
--proxy-bypass-list=localhost;127.0.0.1;::1;kimi.com;*.kimi.com;...
--force-webrtc-ip-handling-policy=disable_non_proxied_udp
--disable-quic
--disable-background-networking
--dns-prefetch-disable
--no-pings
--accept-lang=en-US,en
--lang=en-US
```

Claude 与 Codex 使用同一套代理及隐私参数。启用智能分流后，直连名单也会注入两个应用的 Chromium 绕过参数。

## 五、防护设置

### 网络锁（可选，默认不开）

只允许 Claude / Codex 访问 `127.0.0.1` 和 `::1`，其余 IPv4/IPv6 出站全部阻断。

- 需要管理员权限。
- **副作用**：应用无法自动更新；语音、视频通话可能不可用。
- 更新 Store 应用前先移除网络锁。
- 规则名以 `AI Guard - ` 开头，可一键移除。

### 系统一致性

桌面端读取系统时区。「对齐系统」会设置：

- 时区：`Pacific Standard Time`
- 区域：`en-US`
- 国家：GeoId 244（美国）

首次对齐前会备份到 `state\system-backup.json`，「恢复原设置」可以还原。

## 六、目录结构

```text
AI-Desktop-Guard\
├─ AI 环境守卫.vbs          静默启动入口，不弹控制台
├─ app\
│  ├─ GuardApp.ps1          WPF 界面逻辑
│  ├─ ui.xaml               五页界面与样式
│  └─ aiguard.ico           应用图标
├─ launcher.ps1             体检、启动、分流、地区策略与系统设置
├─ modules\
│  ├─ GitHub.ps1            Git 全局配置、SSH 443 优化、测试与恢复
│  ├─ FailoverRelay.ps1     固定端口本地容错转发器（上游切换/失效回落直连）
│  ├─ ProxyFailover.ps1     通用代理发现、实测、Clash 切节点与直连兜底
│  ├─ ConnectionGuard.ps1   断线守护：监控代理并在断线时切断桌面应用
│  └─ PacServer.ps1         仅监听本机回环的 PAC 规则服务
├─ rules\                   国内、海外与后缀精选规则及来源说明
├─ tests\
│  └─ run-tests.ps1         零依赖自动化自测，不修改系统与网络
├─ config.json              期望地区、代理端口、直连名单、容错策略、启动参数
├─ launcher.cmd             命令行菜单（后备）
├─ bin\                     命令行快捷入口、start-watchdog.vbs、start-relay.vbs、start-proxy-ensure.vbs
├─ docs\macos.md            macOS 移植说明
├─ logs\guard.jsonl         审计日志，运行时生成，不提交
└─ state\                   每台机器独立状态，不提交
   ├─ state.json            可信国家/州省、最近 IP、应用版本
   ├─ routing-backup.json   分流启用前的绕过设置
   ├─ route-test.json       最近一次真实分流测试
   ├─ aiguard.pac           由精选规则生成的本机 PAC 文件
   ├─ pac-server.json       PAC 服务进程信息
   ├─ github-backup.json    GitHub 优化前的 Git 与 SSH 配置
   ├─ github-test.json      最近一次 GitHub HTTPS / SSH 测试
   ├─ proxy-failover.json   自动容错状态与候选实测结果
   ├─ proxy-failover-backup.json 首次接管前的代理配置备份
   ├─ connection-guard.json 断线守护心跳、监控代理与切断记录
   ├─ system-backup.json    系统设置原始备份
   └─ probe-cache.json      环境探测缓存
```

## 七、换一台 Windows 电脑部署

```powershell
git clone git@github.com:asxiuxiu/ai-desktop-guard.git "$env:USERPROFILE\AI-Desktop-Guard"
cd "$env:USERPROFILE\AI-Desktop-Guard"
.\launcher.cmd
```

1. 安装 Claude 和 Codex 的 Store 版，以及 Veee。
2. 在「智能分流」页把 HTTP 端口改成新机器的实际端口。
3. 命令行菜单选择「安装桌面快捷方式」。
4. 先运行一次环境体检，再启用智能分流。网络锁保持可选。

`state\` 与 `logs\` 会自动创建，不要从旧机器复制；可信地区和原始系统设置都应该在新机器上重新记录。

## 八、命令行后备

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action doctor
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action launch -App claude
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action launch -App codex
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action route-enable
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action route-test
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action route-add -Domain example.com
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action route-disable
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action github-optimize
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action github-test
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action github-restore
```

完整动作：`menu` `launch` `doctor` `status` `align` `restore` `lock-install` `lock-remove` `trust-region` `route-enable` `route-disable` `route-add` `route-remove` `route-test` `proxy-save` `proxy-ensure` `proxy-status` `proxy-restore` `proxy-watch-install` `proxy-watch-remove` `relay` `watchdog` `kill-switch-install` `kill-switch-remove` `kill-switch-status` `github-optimize` `github-test` `github-restore` `logs` `install-shortcuts` `open-config`。

## 九、自动化测试

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run-tests.ps1
```

自测使用临时目录和模拟的系统设置，不会修改真实代理、分流、Git 或系统配置，也不依赖 Veee 在线。覆盖范围：

- 配置可解析、国内外规则数量与关键域名、两份名单无重叠且格式合法
- 域名与代理地址规范化、地区键（国家 + 州/省）判定
- 绕过列表、`NO_PROXY`、PAC 地址和 Claude / Codex 启动参数
- 本机 PAC 文件生成与路由优先级；本机有 Node 时实际执行 PAC 验证直连与代理判定
- IP 响应解析（ipwho / ipapi / ipinfo）、信誉评分、DNS 出口、时钟偏差、缓存年龄与探测缓存命中、直连域名缓存复用
- 启动器秒开回归：状态快照读取、静默后台刷新与后台任务可取消
- 所有 `.ps1` 语法、UTF-8 BOM、XAML 元素清单、弹窗跨行回归检查与 WPF 加载

真实链路仍由 `launcher.ps1 -Action route-test` 和 `-Action github-test` 验证。

## 十、常见问题

**Kimi 仍然走代理？**

先在「智能分流」点「测试分流」。如果 Kimi 为 DIRECT，则系统代理和命令行 `NO_PROXY` 已正确；具体客户端若仍异常，检查它是否忽略系统代理、是否内置了代理设置，并在修改分流后完全重启该客户端。

**出口 IP 变了但没有提示？**

只要国家与州/省不变，这是新版预期行为。跨地区才需要确认。

**Claude 登录报 403 / permission_error？**

这可能是账号、组织权限、订阅状态或服务访问策略，环境守卫无法修复。不要在同一节点上高频重试。

**打开应用为什么要等检测？能更快吗？**

应用打开时会先显示上次状态快照，检测在后台进行且不再锁住界面。检测本身也已优化：IP 探测按上次成功的来源优先、多个探测并行执行、单次请求有较短超时；直连出口、DNS、IP 信誉会按时间复用缓存。时钟偏差改为直接读取本机网络可达的公共站点 `Date` 头，不再绕代理。强制刷新时若 Veee 隧道较慢，仍可能需要几秒钟。

**时间检测偶尔失败？**

探测会在多个 HTTPS 服务之间回退；仍失败时只提醒，不会仅凭这一项阻断。
