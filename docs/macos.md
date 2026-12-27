# macOS 平台说明

macOS 版本与 Windows 版本共享业务逻辑，通过 `src/main/darwin.ts` 实现平台适配：

- 通过默认路由对应的网络服务读取系统代理设置用于状态展示；网络分流统一交给 Clash，应用仅在本工具内维护 `launchctl` 用户会话的 `HTTP_PROXY` / `HTTPS_PROXY` 等环境变量（保存 Clash 入口时同步），不修改系统网络服务代理或 PAC。
- Claude / Codex 通过 `open -na --args` 以 `--proxy-server=<Clash 入口>` 及防泄露参数启动。
- 通过独立后台进程维持断线状态守护心跳，桌面窗口退出后仍可继续运行。
- 时区对齐通过管理员授权的 `osascript` 执行 `tm-autotz` 关闭自动时区并修改系统时区，区域语言写入 `AppleLocale` / `AppleLanguages`（可能需要重新登录）。
- macOS 没有与 Windows 按程序防火墙等价的系统接口，使用断线状态监测与 `lsof` 手动直连审计代替防火墙网络锁。
