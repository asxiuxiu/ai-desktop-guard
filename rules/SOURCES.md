# 分流规则来源

本目录是面向 Windows 系统代理的精选规则集，不是上游完整数据的简单复制。

## 上游来源

- [Loyalsoldier/v2ray-rules-dat](https://github.com/Loyalsoldier/v2ray-rules-dat)：每日构建的 `direct-list.txt` 与 `proxy-list.txt`，用于确认域名是否属于对应路由。
- [v2fly/domain-list-community](https://github.com/v2fly/domain-list-community)：按互联网服务类别收集候选域名，递归展开 `include`，忽略正则与关键词规则。
- [MetaCubeX/meta-rules-dat 的 tld-cn](https://github.com/MetaCubeX/meta-rules-dat/blob/meta/geo/geosite/tld-cn.list)：生成 `cn-suffixes.txt`，覆盖 `.cn` 及常见国内品牌/中文 Punycode 后缀。

## 当前精选范围

- `cn-direct.txt`：国内主要互联网、云计算、AI、游戏、影音、电商、出行、金融与运营商服务。候选来自 v2fly 分类，再与 Loyalsoldier 直连名单交叉校验并合并已由上游覆盖的子域名。
- `proxy.txt`：常见海外 AI、开发、搜索、社交、影音与生产力服务。候选来自 v2fly 分类，再与 Loyalsoldier 代理名单交叉校验。海外规则优先于国内规则。
- `steam-direct.txt`：Steam 游戏内容、客户端更新与国内下载镜像，优先于代理名单直连，并同步到系统绕过列表与 `NO_PROXY`。
- `steam-proxy.txt`：Steam 商店、社区、账号接口与网页素材走代理，避免把整个 Steam 服务送入代理而拖慢游戏下载。
- `cn-suffixes.txt`：国内顶级后缀。命中后缀的域名直接连接。

`config.json` 的 `routing.directDomains` 是核心直连与启动参数兜底；`routing.customDomains` 保存用户在应用中添加的自定义直连域名。

## 路由顺序

1. 本机回环、局域网主机名直连。
2. OpenAI、Claude 等强制代理域名走可信代理。
3. Steam 游戏内容、客户端更新与下载镜像优先直连。
4. 其余直连域名优先于海外代理名单。
5. 海外代理名单走当前代理。
6. 国内后缀命中时直连。
7. 其他未命中域名交由本机自适应转发器选择线路。

Windows 系统代理由本机 PAC 文件执行完整规则，避免 WinINet 对超长 `ProxyOverride` 的容量限制。`NO_PROXY` 同步核心直连规则与国内后缀；若未来超过 30,000 字符，会自动收缩为核心域名与后缀。Claude/Codex 的启动参数只携带核心域名与后缀，避免命令行长度上限。

PAC 服务只监听 `127.0.0.1`，仅提供规则文件和健康检查，不转发用户流量。关闭智能分流会恢复原 PAC 设置并停止该服务。
