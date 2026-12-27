# AI 环境守卫

macOS 与 Windows 共用的 AI 环境安全工作台。网络代理统一由 **Clash（Clash Verge Rev）** 接管；本工具专注 Claude / Codex 的带参启动、出口与地区体检、系统环境一致性、断线状态监测、GitHub 连接和审计日志。

当前版本使用 Electron、React 和 TypeScript。两个平台共享业务逻辑，只有应用激活、防火墙、时区等原生调用由平台适配器分别实现。

## 功能

| 页面 | 能力 |
| --- | --- |
| 启动台 | Claude / Codex 安装与运行状态、启动前体检、跨地区确认、Clash 代理入口与隐私参数启动；未安装时提供官方下载入口 |
| 环境体检 | 出口 IP、州省一致性、IP 信誉与类型、DNS 出口、网络时钟、时区、区域、版本与单实例 |
| 防护设置 | Clash 代理入口配置与同步、断线状态监测、可信地区、系统一致性、平台网络防护（防火墙网络锁 / 直连审计）、GitHub 连接优化、配置与备份恢复 |
| 运行日志 | 本机 JSONL 审计记录 |

设计原则与边界：

- **分流交给 Clash**：本工具不再内置 PAC 服务、自适应本地转发器、国内外域名名单或代理自动容错切换，也不改写系统代理或 PAC。默认 Clash 入口为 `http://127.0.0.1:7897`（可在防护设置中修改端口或地址），由 Clash 内部规则决定 AI 走 getcloud、其他流量走 Veee / MiaoSS、国内直连。
- 启动 Claude / Codex 时传入 `--proxy-server=<Clash 入口>`、`--proxy-bypass-list=localhost;127.0.0.1;::1` 与防泄露参数（禁用 WebRTC 非代理 UDP、禁用 QUIC、禁用 DNS 预取、`en-US` 语言参数）。保存 Clash 入口时会同步用户环境变量 `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY`（大小写）与 `NO_PROXY=localhost,127.0.0.1,::1`，并同步已启用的 GitHub 代理配置。
- 后台启动时会检查旧版本遗留的环境变量：若仍指向已停用的 `15239` 转发端口，自动改为当前 Clash 入口。
- 启动门禁（体检阻断、跨地区确认、运行中确认重启）保持不变；启动前巡检在当前代理端口可达且最近 15 秒已有体检结果时复用缓存，修复后的复检强制重新探测。
- GitHub HTTPS 与 SSH 443 优化统一使用 Clash 入口，保留 Git 全局配置和 SSH 配置备份，支持恢复和真实认证测试；代理变更只做本地配置静默同步。
- 断线守护至多每 5 分钟检查一次 Claude / Codex 实际服务地址，不可达时保留应用进程、等待客户端自动重连，并记录故障与恢复日志。
- 单实例、托盘常驻、登录自启、快照秒开、后台巡检与完整运行日志。
- 顶栏检查 GitHub Release，按平台与芯片架构选择安装包，SHA-512 校验后打开安装器。

## 平台差异

| 能力 | Windows 10 / 11 x64 | macOS |
| --- | --- | --- |
| Claude / Codex | MSIX 包识别与 `IApplicationActivationManager` 参数激活 | `/Applications` 与用户 Applications，使用 `open -na --args` |
| Codex 应用包 | `OpenAI.Codex` | 识别 `Codex.app` 或 `ChatGPT.app` |
| 用户环境代理 | 用户注册表环境变量（不改写系统代理） | `launchctl` 用户会话环境（不改写系统网络服务代理） |
| 严格网络锁 | 可选 Windows 防火墙按程序出站规则（仅放行本机回环），需要管理员授权 | 使用断线状态监测与 `lsof` 非回环连接审计 |
| 时区与区域 | 时区、Culture、GeoId；对齐时关闭自动时区，提权后修改 | 时区需管理员授权；对齐时关闭自动时区；AppleLocale / AppleLanguages 可能需要重新登录 |

## 开发

推荐 Node 24 与 pnpm 10。

```bash
pnpm install --frozen-lockfile
pnpm dev
```

`pnpm dev` 先执行类型检查和主进程构建，再启动 Vite 与 Electron。开发数据默认写入项目 `.tmpdata/dev`。只有明确设置以下变量时，开发版才启用常驻后台守护：

```bash
AIGUARD_ENABLE_BACKGROUND=1 pnpm dev
```

常用命令：

```bash
pnpm typecheck       # TypeScript 全量检查
pnpm test            # 单元测试
pnpm build           # 主进程、预加载、后台与渲染层生产构建
pnpm test:e2e        # 真实 Electron 窗口端到端测试
```

端到端测试使用隔离数据目录和 `AIGUARD_TEST_MODE=1` 演示状态，不读取或修改真实系统代理、防火墙、Git 与 SSH 配置。

## 构建安装包

```bash
pnpm package         # 当前平台目录构建，输出 release/
pnpm package:mac     # macOS x64 + arm64，DMG 与 ZIP
pnpm package:win     # Windows x64，NSIS 安装包
```

推送 `v*` 标签会触发 `.github/workflows/release.yml`，构建并上传各平台安装包与更新元数据。

## 数据与恢复

默认数据目录：

- macOS：`~/Library/Application Support/ai-desktop-guard/`
- Windows：`%APPDATA%/ai-desktop-guard/`

```text
config.json                 当前配置
state/state.json            可信地区、应用版本、界面偏好
state/last-status.json      最近状态快照
state/system-backup.json    系统时区与区域备份
state/github-backup.json    Git 与 SSH 原配置备份
state/github-test.json      最近一次 HTTPS / SSH 实测
state/connection-guard.json 断线守护心跳与状态
state/background.json       后台进程心跳
logs/guard.jsonl            本机审计日志
```

「关闭窗口」默认最小化到托盘，后台守护继续运行。「退出界面」退出桌面壳，独立后台仍维持断线守护心跳。

## 目录结构

```text
src/shared/             数据契约、配置类型、工具函数
src/main/               体检、启动、GitHub、断线守护、后台与 IPC
src/main/proxy.ts       Clash 入口规范化与启动参数构建
src/main/windows.ts     Windows 原生适配器
src/main/darwin.ts      macOS 原生适配器
src/renderer/           React 四页工作台与明暗主题
assets/                 跨平台应用图标
tests/                  不修改系统状态的单元测试
e2e/                    隔离环境 Electron 端到端用例
legacy/windows/         旧 PowerShell / WPF 后备版本，不参与新应用运行
```
