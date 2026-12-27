import { useEffect, useState } from 'react';
import { useGuard } from '../App';
import { Badge, Toggle } from '../components/Common';
import { Icon } from '../components/Icon';
import { formatDateTime } from '../lib/format';

export function ShieldPage() {
  const { status, busy, run, confirm } = useGuard();
  const [proxy, setProxy] = useState(() => status.proxy.configuredUrl);
  useEffect(() => { setProxy(status.proxy.configuredUrl); }, [status.proxy.configuredUrl]);
  const align = async () => {
    if (!await confirm({ title: '对齐系统时区与区域', message: `将关闭系统自动时区，把时区设置为 ${status.system.expectedTimezone}，区域设置为 ${status.system.expectedCulture}。会请求管理员授权，区域变更可能需要重新登录。原设置（含自动时区开关）会先备份。`, confirmLabel: '备份并对齐' })) return;
    await run('system-align');
  };
  const installLock = async () => {
    if (!await confirm({ title: '启用严格网络锁', message: 'Windows 防火墙将只允许 Claude / Codex 访问本机回环地址。自动更新、语音和视频通话可能不可用；更新应用前应先移除网络锁。', confirmLabel: '启用网络锁', danger: true })) return;
    await run('lock-install');
  };
  const optimizeGithub = async () => {
    if (!await confirm({ title: '优化 GitHub 连接', message: '将修改 Git 全局代理和 ~/.ssh/config 中的 github.com 配置，统一走 Clash 代理入口。原值会完整备份，之后可以一键恢复。', confirmLabel: '备份并优化' })) return;
    await run('github-optimize');
  };
  return <div className="page shield-page">
    <div className="page-heading"><div><p className="eyebrow">PROTECTION & RECOVERY</p><h1>防护设置</h1><p>所有网络代理统一走 Clash 入口，本工具只负责应用启动与环境安全。</p></div></div>
    <section className="panel protection-panel">
      <div className="protection-row"><div className="strip-icon"><Icon name="shield" size={20} /></div><div><h2>网络分流交给 Clash</h2><p>AI 走 getcloud、其他走 Veee / MiaoSS、国内直连均由 Clash Verge 规则决定。本工具不再启用 PAC 或本地转发器，也不改写系统代理。</p><span className="meta">Clash 入口 {status.proxy.url} · 系统代理保持由 Clash Verge 管理</span></div><Badge tone={status.proxy.ok ? 'ok' : 'warn'}>{status.proxy.ok ? 'CLASH 正常' : '入口不可用'}</Badge></div>
      <div className="protection-row"><div className="strip-icon"><Icon name="refresh" size={20} /></div><div><h2>断线状态监测</h2><p>只探测 Claude / Codex 实际服务地址；不可达时保留进程等待自动重连，不切断应用或切换代理。</p><span className="meta">{status.connectionGuard.detail}</span></div><Toggle label="断线状态监测" checked={status.connectionGuard.enabled} disabled={busy === 'settings'} onChange={checked => void run('settings', { guardEnabled: checked })} /></div>
    </section>
    <div className="shield-grid">
      <section className="panel setting-card"><div className="panel-head"><h2>Clash 代理入口</h2></div><div className="setting-content"><p className="meta">用于 Claude / Codex 启动参数（--proxy-server）与同步用户环境变量。</p><form className="proxy-form" onSubmit={event => { event.preventDefault(); void run('proxy-save', { proxy }); }}><label>HTTP 代理地址或端口<input className="input mono" aria-label="Clash 代理地址" value={proxy} onChange={event => setProxy(event.target.value)} /></label><div className="row-actions"><button className="btn btn-primary" disabled={busy === 'proxy-save'}>保存并同步</button><button type="button" className="btn" disabled={busy === 'proxy-check'} onClick={() => void run('proxy-check')}>检测连接</button></div></form><p className="meta">后台心跳 {formatDateTime(status.connectionGuard.lastHeartbeat)}</p><div className="row-actions"><button className="btn btn-ghost" onClick={() => void window.aiguard.openPath('config')}><Icon name="settings" />打开配置</button><button className="btn btn-ghost" onClick={() => void window.aiguard.openPath('data')}><Icon name="folder" />数据目录</button></div></div></section>
      <section className="panel setting-card"><div className="panel-head"><div className="row"><h2>{status.firewall.mode === 'firewall' ? '网络锁（可选）' : 'macOS 直连审计'}</h2><Badge tone={status.firewall.enabled ? 'ok' : 'neutral'}>{status.firewall.enabled ? '已启用' : '未启用'}</Badge></div></div><div className="setting-content"><p>{status.firewall.mode === 'firewall' ? '只允许 Claude / Codex 访问本机回环地址（含 Clash 本地端口），其余出站由 Windows 防火墙阻断。' : 'macOS 使用断线状态监测与连接审计；可检查受保护应用是否存在非回环 TCP 连接。'}</p><div className="hint-bar">{status.firewall.detail}</div><div className="row-actions">{status.firewall.mode === 'firewall' ? <><button className="btn" onClick={() => void installLock()}>启用网络锁</button><button className="btn btn-ghost" onClick={() => void run('lock-remove')}>移除规则</button></> : <><button className="btn" onClick={() => void run('audit', { app: 'claude' })}>审计 Claude</button><button className="btn" onClick={() => void run('audit', { app: 'codex' })}>审计 Codex</button></>}</div></div></section>
      <section className="panel setting-card"><div className="panel-head"><h2>系统一致性</h2></div><div className="setting-content"><dl className="facts"><div><dt>当前时区</dt><dd>{status.system.timezone}</dd></div><div><dt>期望时区</dt><dd>{status.system.expectedTimezone}</dd></div><div><dt>系统区域</dt><dd>{status.system.culture}</dd></div><div><dt>自动时区</dt><dd>{status.system.autoTimezone ? '已开启（对齐时会关闭）' : '已关闭'}</dd></div>{status.system.geoId != null ? <div><dt>GeoId</dt><dd>{status.system.geoId}</dd></div> : null}</dl><div className="row-actions"><button className="btn" onClick={() => void align()}>备份并对齐系统</button><button className="btn btn-ghost" onClick={() => void run('system-restore')}>恢复原设置</button></div></div></section>
      <section className="panel setting-card"><div className="panel-head"><h2>可信地区</h2></div><div className="setting-content"><p>按国家与州/省校验，同地区换 IP 不拦截。</p><dl className="facts"><div><dt>Claude</dt><dd>{status.apps.claude.trustedRegion || '尚未记录'}</dd></div><div><dt>Codex</dt><dd>{status.apps.codex.trustedRegion || '尚未记录'}</dd></div><div><dt>当前出口</dt><dd>{status.ip ? `${status.ip.region}, ${status.ip.country}` : '无法读取'}</dd></div></dl><button className="btn" disabled={!status.ip || busy === 'trust-region'} onClick={() => void run('trust-region')}>记录当前地区</button></div></section>
    </div>
    <section className="github-section panel"><div className="strip-icon"><Icon name="github" size={22} /></div><div><div className="row"><h2>GitHub 连接优化</h2><Badge tone={status.github.sshOptimized ? 'ok' : 'neutral'}>{status.github.sshOptimized ? '已优化' : '可优化'}</Badge></div><p>{status.github.lastTest?.detail ?? `Git HTTPS 与 SSH 443 统一走 ${status.proxy.configuredUrl}；不修改 hosts 或证书校验。`}</p></div><div className="row-actions"><button className="btn btn-ghost" disabled={!status.github.backupExists} onClick={() => void run('github-restore')}>恢复原配置</button><button className="btn" disabled={busy === 'github-test'} onClick={() => void run('github-test')}>测试</button><button className="btn btn-primary" disabled={busy === 'github-optimize'} onClick={() => void optimizeGithub()}>优化并测试</button></div></section>
    <div className="quiet-note">环境一致性用于降低可控的网络与配置风险。支付渠道、账号共用和服务商规则仍需分别管理。</div>
  </div>;
}
