# AI 环境守卫 · Claude / Codex 桌面端

一个桌面应用，把 **Claude 桌面端** 和 **Codex 桌面端**（Microsoft Store / MSIX 版本）最容易触发风控的几项环境因素固定住。

原来是 5 个分散的图标，现在合并成一个应用：启动台、体检报告、防护设置、运行日志四页都在同一个窗口里。

> 先说清楚：没有任何工具能 100% 保证不封号。这个应用做的是把**可控的环境变量**固定住，
> 降低「IP 跳变、时区/地区与出口不一致、WebRTC/DNS 泄露、旧实例绕过代理」这几类环境风险。
> 支付渠道、账号共用、多账号混用这些，仍然需要你自己控制。

---

## 平台支持

| 平台 | 状态 |
| --- | --- |
| Windows 10 / 11（x64） | 完整支持，本仓库就是这一版 |
| macOS | **跑不起来**。界面是 WPF，后端是 PowerShell + Windows 防火墙 + 注册表时区，全部是 Windows 专有实现 |
| Linux | 同样跑不起来 |

克隆到 Mac 只能读代码和看设计。macOS 需要单独一版实现，思路和对应关系见 [`docs/macos.md`](docs/macos.md)。

---

## 一、怎么打开

双击桌面上的 **「AI 环境守卫」**（开始菜单里也有同一个）。

- 整个应用只有一个入口，原来的「Claude 安全启动」「Codex 安全启动」「AI 环境体检」「系统对齐」都已合并进去。
- 打开后会自动做一次环境检测，先显示上一次的缓存结果，随后在后台刷新。
- 窗口是无边框圆角卡片，标题栏可以拖动，右上角是最小化和关闭。

### 四个页面

| 页面 | 作用 |
| --- | --- |
| **启动台** | 两张应用卡片（Claude / Codex），点「启动」走完整体检后启动；下方是 6 个环境指标 |
| **体检** | Claude 与 Codex 的逐项检查结果，绿点通过、黄点提醒、红点阻断 |
| **防护** | 网络锁、系统一致性、IP 锁定、代理配置，开关都在这里 |
| **日志** | 每次体检、启动、环境变更的审计记录 |

---

## 二、点「启动」之后发生什么

1. **完整实时体检**（故意不用缓存）：
   代理端口 → 出口 IP → IP 信誉 → IP 类型 → DNS 出口 → 时钟偏差 →
   IP 锁定 → 系统时区 → 系统区域 → 系统国家 → 单实例 → 应用版本
2. **有阻断项**：不启动，弹窗列出具体原因，可以直接跳到体检页。
3. **应用已经在运行**：确认后先关闭旧实例再启动。新启动不会把代理参数注入已运行的实例，
   这是很多人「明明开了代理却还是直连」的原因。
4. **出口 IP 和上次记录不同**：默认不信任，需要你确认这是固定节点。
   同账号在短时间内跨地区跳变，是主要封号风险之一。
5. **全部通过**：用 MSIX 应用身份（`IApplicationActivationManager`）激活，并注入参数：
   ```
   --proxy-server=http://127.0.0.1:15236
   --force-webrtc-ip-handling-policy=disable_non_proxied_udp
   --disable-quic
   --disable-background-networking
   --dns-prefetch-disable
   --no-pings
   --accept-lang=en-US,en
   --lang=en-US
   ```
6. 记录本次 IP、版本、系统时区到 `logs\guard.jsonl`。

Claude 与 Codex 的启动参数是同一套；Codex 的网络服务和 `app\resources\codex.exe` 后端都会走代理。

---

## 三、防护设置

### 网络锁（可选）
只允许 Claude / Codex 访问 `127.0.0.1` 和 `::1`，其余 IPv4/IPv6 出站全部阻断。
装上之后，WebRTC、QUIC、直连 DNS、遥测、自动更新都出不去。

- 需要管理员权限，点「启用网络锁」后确认即可。
- **副作用**：应用无法自动更新（更新 Store 应用前先移除网络锁）；语音、视频通话可能不可用。
- 规则名统一以 `AI Guard - ` 开头，随时可以一键移除。

### 系统一致性
桌面端读的是**系统**时区，不是环境变量，所以时区必须和出口 IP 对得上。

- 「对齐」：时区 → `Pacific Standard Time`，区域 → `en-US`，国家 → GeoId 244（美国）。
- 首次对齐前会把原设置备份到 `state\system-backup.json`，「恢复原设置」可以还原。
- 对齐后系统时钟会显示洛杉矶时间，比北京时间慢 16 小时，这是刻意的。

### IP 锁定
为 Claude 和 Codex 各记一个可信出口 IP，启动前核对。换了节点会要求你确认，
避免「今天美国、明天日本」这种对账号很危险的行为。

### 代理与配置
显示当前代理地址，可以直接打开 `config.json` 修改。改完重新打开应用生效。

---

## 四、常见问题

**体检被拦截，提示系统时区不对**
说明系统时区不是 `Pacific Standard Time`。到「防护」页点「对齐」，过 UAC 后重新检测。
如果不想改系统时钟，把 `config.json` 里 `system.requireTimezoneMatch` 改成 `false`，
此时只提醒、不阻断。

**出口 IP 变了**
先检查代理节点是不是切换了。确认这就是你的固定节点，再在弹窗里点「信任并启动」，
或到「防护 → IP 锁定 → 信任当前 IP」。

**Claude 登录报 403 / permission_error**
这是账号或组织权限、订阅状态层面的问题，环境守卫修不了，反复重试同一节点也没有意义。
建议去官网确认账号状态，不要在同一节点上高频重试，也不要频繁切换账号。

**更新 Store 应用**
先「移除网络锁」，更新完再「启用网络锁」。

**日志在哪里**
应用里的「日志」页；原始文件 `logs\guard.jsonl`，一行一条 JSON。

---

## 五、目录结构

```
AI-Desktop-Guard\
├─ AI 环境守卫.vbs          静默启动入口（快捷方式指向它，不弹黑框）
├─ app\
│  ├─ GuardApp.ps1          应用主程序（界面逻辑）
│  ├─ ui.xaml               界面布局与样式
│  └─ aiguard.ico           应用图标
├─ launcher.ps1             环境守卫核心（体检、启动、对齐、网络锁）
├─ config.json              期望国家/时区/区域、代理地址、启动参数
├─ launcher.cmd             命令行菜单（后备）
├─ bin\                     命令行快捷入口（后备，不占桌面）
├─ docs\macos.md            macOS 移植说明（现版本不支持 macOS）
├─ logs\guard.jsonl         审计日志（运行时生成，不提交）
└─ state\                   运行时状态，不提交
   ├─ state.json            可信 IP、上次版本
   ├─ system-backup.json    系统设置原始备份
   └─ probe-cache.json      界面用的探测缓存（45 秒）
```

---

## 六、换一台 Windows 电脑部署

```powershell
git clone https://github.com/asxiuxiu/ai-desktop-guard.git "$env:USERPROFILE\AI-Desktop-Guard"
cd "$env:USERPROFILE\AI-Desktop-Guard"
.\launcher.cmd
```

1. 先在目标机器上装好 Claude 和 Codex 的 Store 版（或让它们自动更新到最新）。
2. 打开 `config.json`，把 `proxy.url` 改成那台机器上代理客户端的实际端口。
3. 运行 `.\launcher.cmd`，菜单里选「安装桌面快捷方式」。
4. 从桌面图标打开，先点「体检」跑一遍，再决定要不要开网络锁、要不要对齐系统时区。

`state\` 和 `logs\` 不存在会自动创建，不需要从旧机器拷贝 —— 换了机器，可信 IP 和系统备份本来就该重新记录。

## 七、命令行后备

图形界面下面还是同一套脚本，需要批量或远程操作时可以直接用：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action doctor
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action launch -App claude
powershell -NoProfile -ExecutionPolicy Bypass -File launcher.ps1 -Action status -StatusFile out.json
```

`-Action` 可选：`menu` `launch` `doctor` `status` `align` `restore` `lock-install` `lock-remove` `trust-ip` `logs` `install-shortcuts` `open-config`。

`bin\` 里的 8 个 `.cmd` 仍然可用，只是不再放到桌面上。

---

## 八、边界

- 只降低环境侧风险，不承诺不封号。
- 不会修改 Claude / Codex 的安装文件，不会 hook 进程，只做启动参数注入和系统设置对齐。
- 系统时区、区域、防火墙规则都是真实的系统级改动，都有对应的还原入口。
- 探测会访问 ipinfo、ip-api、Scamalytics、Cloudflare 的公开接口，全部走你配置的代理。
