# AI 环境守卫

macOS 与 Windows 共用的 AI 环境安全工作台。统一管理 Claude / Codex 的代理启动、出口与地区体检、智能分流、代理容错、断线状态监测、GitHub 连接和审计日志。

当前版本使用 Electron、React 和 TypeScript。两个平台共享业务逻辑，只有系统代理、应用激活、防火墙等原生调用由平台适配器分别实现。界面采用暖灰工作台、明暗主题、紧凑导航轨和可键盘操作的原生控件。

## 功能

| 页面 | 能力 |
| --- | --- |
| 启动台 | Claude / Codex 安装与运行状态、启动前体检、跨地区确认、代理与隐私参数启动；阻断时提供一键修复，未安装时提供官方下载入口 |
| 智能分流 | 本机 PAC、AI 强制代理、国内直连与海外代理名单、自定义域名、未知域名双路测速与吞吐学习、真实路由请求测试 |
| 环境体检 | 出口 IP、州省一致性、IP 信誉与类型、DNS 出口、网络时钟、时区、区域、版本与单实例 |
| 防护设置 | 自动容错、断线状态监测、可信地区、系统一致性、平台网络防护、配置与备份恢复 |
| 运行日志 | 本机 JSONL 审计记录、搜索、打开日志目录 |

高级能力包括：

- 自动发现配置、环境变量、系统代理和常见代理进程的本机回环端口，真实测量出口并报告可信地区候选；默认保持当前代理，只有显式开启自动切换或手动巡检时才选择其他代理。
- 阻断应用的一键修复：代理巡检、分流修复、可选系统一致性对齐与修复后复检；无法自动处理的项目保留具体原因。
- Clash HTTP 控制器与 Windows 命名管道救援：仅在允许切换代理时按地区节点选择出口，失败时恢复原选择。
- `127.0.0.1:15239` 固定端口自适应转发；未命中强制规则的主机比较直连与代理，记录实际吞吐并定期复测。CONNECT 握手有超时，隧道建立后没有空闲超时，SSE 与 WebSocket 可长期保持。
- 断线守护至多每 5 分钟检查一次 Claude / Codex 实际服务地址，正常时只请求首个地址，失败时才尝试备用地址；只在故障开始与恢复时写日志。不可达时保留应用进程，等待客户端自动重连，不自动切断应用或切换代理。
- GitHub HTTPS 与 SSH 443 优化，保留 Git 全局配置和 SSH 配置备份，支持恢复和真实认证测试。
- 单实例、托盘常驻、登录自启、快照秒开、后台巡检与完整运行日志。
- 顶栏检查 GitHub Release，按 Windows / macOS 与芯片架构选择安装包，显示下载进度，SHA-512 校验后打开安装器；已下载文件校验有效时直接复用。

## 平台差异

| 能力 | Windows 10 / 11 x64 | macOS |
| --- | --- | --- |
| Claude / Codex | MSIX 包识别与 `IApplicationActivationManager` 参数激活 | `/Applications` 与用户 Applications，使用 `open -na --args` |
| Codex 应用包 | `OpenAI.Codex` | 识别 `Codex.app` 或 `ChatGPT.app` |
| 系统代理 | 当前用户 Internet Settings 与环境变量 | 当前网络服务 `networksetup` 与 `launchctl` 用户会话环境 |
| PAC / 转发器 | 仅监听 `127.0.0.1` | 仅监听 `127.0.0.1` |
| 严格网络锁 | 可选 Windows 防火墙按程序出站规则，需要管理员授权 | 使用断线状态监测与 `lsof` 非回环连接审计 |
| 时区与区域 | 时区、Culture、GeoId；对齐时关闭自动时区，提权后修改 | 时区需管理员授权；对齐时关闭自动时区；AppleLocale / AppleLanguages 可能需要重新登录 |
| 安装包 | NSIS x64 | DMG / ZIP，Intel 与 Apple Silicon |

`--proxy-server` 管理 Chromium 网络栈。拥有独立原生辅助进程的应用组件可能不经过该通道，macOS 可用手动直连审计核对实际连接。

## 开发

推荐 Node 24 与 pnpm 10。

```bash
pnpm install --frozen-lockfile
pnpm dev
```

`pnpm dev` 先执行类型检查和主进程构建，再启动 Vite 与 Electron。开发数据默认写入项目 `.tmpdata/dev`，不会自动启动接管系统代理的后台进程。只有明确设置以下变量时，开发版才启用常驻后台及自动容错：

```bash
AIGUARD_ENABLE_BACKGROUND=1 pnpm dev
```

常用命令：

```bash
pnpm typecheck       # TypeScript 全量检查
pnpm test            # 规则、PAC、转发器等单元测试
pnpm build           # 主进程、预加载、后台与渲染层生产构建
pnpm test:e2e        # 真实 Electron 窗口端到端测试
AIGUARD_REAL_SYSTEM_TEST=1 pnpm test:real:mac  # macOS 真实系统回归，结束后恢复原配置
```

端到端测试使用隔离数据目录和明确标记的测试状态，不读取或修改真实代理、防火墙、Git 与 SSH 配置。

## 构建安装包

```bash
pnpm package         # 当前平台目录构建，输出 release/
pnpm package:mac     # macOS x64 + arm64，DMG 与 ZIP
pnpm package:win     # Windows x64，NSIS 安装包
```

macOS 构建默认不签名，便于本地验证。分发前可配置自己的 Developer ID 与公证流程。Windows 构建关闭了可执行文件签名/元数据编辑，以便从 macOS 交叉构建；正式分发时可恢复该选项并配置签名证书。

推送 `v*` 标签会触发 `.github/workflows/release.yml`。工作流分别在 macOS Intel、macOS Apple Silicon 和 Windows runner 上安装依赖、执行类型检查、单元测试与 Electron 用例，再构建安装包。三个平台全部通过后，发布任务会将对应 DMG、ZIP、NSIS 和更新元数据上传到同名 GitHub Release。

## 检查更新

点击顶栏下载图标即可检查 GitHub 最新 Release。应用启动后也会静默检查一次，发现新版本时在图标上显示标记。

更新器使用 `latest-mac.yml` / `latest.yml` 中的文件大小和 SHA-512 与 Release 资产交叉核对。macOS 按 Intel (`x64`) 或 Apple Silicon (`arm64`) 下载 DMG，Windows 下载 x64 NSIS。大安装包先实测直连和当前代理的下载吞吐，再用更快线路执行 8 段 Range 并行下载；未完成分段保留续传，完整分段自动复用，合并后验证总大小和 SHA-512。校验通过后自动打开安装器；macOS 在 DMG 中拖入 Applications 完成替换，Windows 按安装向导升级。已下载且校验有效的文件不会重复下载。

更新包统一命名为：

```text
ai-desktop-guard-版本号-mac-x64.dmg
ai-desktop-guard-版本号-mac-arm64.dmg
ai-desktop-guard-版本号-win-x64.exe
```

## 数据与恢复

默认数据目录：

- macOS：`~/Library/Application Support/ai-desktop-guard/`
- Windows：`%APPDATA%/ai-desktop-guard/`

```text
config.json                 当前配置
state/state.json            可信地区、应用版本、界面偏好
state/last-status.json      最近状态快照
state/routing-backup.json   分流启用前的系统代理备份
state/route-performance.json 各主机直连与代理的延迟、吞吐样本
state/proxy-failover*.json  容错状态与接管前备份
state/github-backup.json    Git 与 SSH 原配置备份
state/github-test.json      最近一次 HTTPS / SSH 实测
state/connection-guard.json 断线守护心跳与切断计数
state/background.json       后台进程心跳
logs/guard.jsonl            本机审计日志
```

在源码目录从旧版升级时，首次启动会迁移旧 `config.json` 和 `state/state.json` 中的可信地区与版本记录。不同机器的备份不应互相复制，系统代理和可信地区需要在新机器上重新核对。

「关闭窗口」默认最小化到托盘，后台继续运行。「退出界面」只退出桌面壳，独立后台仍维持已启用的 PAC、转发与守护。关闭自动容错后，用户代理会改回当前配置的本机代理，避免继续指向已停止的固定端口。

## 规则与架构

完整国内外规则继续共用 `rules/`。本机与局域网地址始终直连；OpenAI、Claude 等 `forceProxyDomains` 强制走可信代理，且不能被自定义直连覆盖；其余用户直连规则优先于海外名单与国内后缀。Steam 使用专项分流：商店、社区与网页素材走代理，游戏内容、客户端更新和下载镜像优先直连。未命中强制规则的主机进入本机自适应转发器，按连接延迟和实际吞吐选择线路，每 5 分钟重新学习。来源和维护方式见 `rules/SOURCES.md`。

```text
src/shared/             数据契约、配置类型、域名与地区工具
src/main/               体检、分流、GitHub、容错、转发、后台与 IPC
src/main/darwin.ts      macOS 原生适配器
src/main/windows.ts     Windows 原生适配器
src/renderer/           React 五页工作台与明暗主题
assets/                 跨平台应用图标
scripts/                开发、主进程构建脚本
tests/                  不修改系统状态的单元测试
e2e/                    隔离环境 Electron 端到端用例
legacy/windows/         旧 PowerShell / WPF 后备版本，不参与新应用运行
```

新应用不调用 `legacy/windows` 中的脚本。旧文件只用于回溯和临时命令行后备，不再作为两套界面并行维护。

## 验证边界

单元测试和 Electron 用例不替代真实网络与系统权限验证。发布前分别在目标系统执行：

1. 启用、测试、关闭智能分流，并确认系统代理和 PAC 恢复。
2. 启动 Claude / Codex，核对进程参数与可信地区确认。
3. 测试手动代理切换、长连接与断线重连，确认代理失败时请求失败且应用进程保持运行。
4. 优化并恢复 GitHub，核对 Git 配置和 SSH 认证。
5. Windows 验证防火墙安装/移除；macOS 验证时区授权与直连审计。
