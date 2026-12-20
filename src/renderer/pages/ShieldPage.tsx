import { useGuard } from '../App';
import { Badge, Toggle } from '../components/Common';
import { Icon } from '../components/Icon';
import { formatDateTime } from '../lib/format';

export function ShieldPage() {
  const { status, busy, run, confirm } = useGuard();
  const align = async () => {
    if (!await confirm({ title: '对齐系统时区与区域', message: `将关闭系统自动时区，把时区设置为 ${status.system.expectedTimezone}，区域设置为 ${status.system.expectedCulture}。会请求管理员授权，区域变更可能需要重新登录。原设置（含自动时区开关）会先备份。`, confirmLabel: '备份并对齐' })) return;
    await run('system-align');
  };
  const installLock = async () => {
    if (!await confirm({ title: '启用严格网络锁', message: 'Windows 防火墙将只允许 Claude / Codex 访问本机回环地址。自动更新、语音和视频通话可能不可用；更新应用前应先移除网络锁。', confirmLabel: '启用网络锁', danger: true })) return;
    await run('lock-install');
  };
  return <div className="page shield-page">
    <div className="page-heading"><div><p className="eyebrow">PROTECTION & RECOVERY</p><h1>防护设置</h1><p>每项保护都显示实际状态、平台能力和恢复入口。</p></div></div>
    <section className="panel protection-panel">
      <div className="protection-row"><div className="strip-icon"><Icon name="refresh" size={20} /></div><div><h2>代理自动容错</h2><p>巡检本机代理并维护固定端口转发，是否更换代理由下方开关单独控制。</p><span className="meta">{status.failover.reason} · {status.failover.relayUrl}</span></div><Toggle label="代理自动容错" checked={status.failover.enabled} disabled={busy === 'settings'} onChange={checked => void run('settings', { failoverEnabled: checked })} /></div>
      <div className="protection-row"><div className="strip-icon"><Icon name="refresh" size={20} /></div><div><h2>代理自动切换</h2><p>默认保持当前代理。开启后，后台才可在当前代理不可用时选择其他可信地区代理。</p><span className="meta">手动巡检始终可以显式选择可用代理。</span></div><Toggle label="允许自动切换代理" checked={status.failover.autoSwitch} disabled={busy === 'settings' || !status.failover.enabled} onChange={checked => void run('settings', { failoverAutoSwitch: checked })} /></div>
      <div className="protection-row"><div className="strip-icon"><Icon name="shield" size={20} /></div><div><h2>断线状态监测</h2><p>只探测 Claude / Codex 实际服务地址；不可达时保留进程等待自动重连，不切断应用或切换代理。</p><span className="meta">{status.connectionGuard.detail}</span></div><Toggle label="断线状态监测" checked={status.connectionGuard.enabled} disabled={busy === 'settings'} onChange={checked => void run('settings', { guardEnabled: checked })} /></div>
    </section>
    <div className="shield-grid">
      <section className="panel setting-card"><div className="panel-head"><div className="row"><h2>{status.firewall.mode === 'firewall' ? '网络锁（可选）' : 'macOS 直连审计'}</h2><Badge tone={status.firewall.enabled ? 'ok' : 'neutral'}>{status.firewall.enabled ? '已启用' : '未启用'}</Badge></div></div><div className="setting-content"><p>{status.firewall.mode === 'firewall' ? '只允许 Claude / Codex 访问本机回环地址，其余出站由 Windows 防火墙阻断。' : 'macOS 使用断线状态监测与连接审计；可检查受保护应用是否存在非回环 TCP 连接。'}</p><div className="hint-bar">{status.firewall.detail}</div><div className="row-actions">{status.firewall.mode === 'firewall' ? <><button className="btn" onClick={() => void installLock()}>启用网络锁</button><button className="btn btn-ghost" onClick={() => void run('lock-remove')}>移除规则</button></> : <><button className="btn" onClick={() => void run('audit', { app: 'claude' })}>审计 Claude</button><button className="btn" onClick={() => void run('audit', { app: 'codex' })}>审计 Codex</button></>}</div></div></section>
      <section className="panel setting-card"><div className="panel-head"><h2>系统一致性</h2></div><div className="setting-content"><dl className="facts"><div><dt>当前时区</dt><dd>{status.system.timezone}</dd></div><div><dt>期望时区</dt><dd>{status.system.expectedTimezone}</dd></div><div><dt>系统区域</dt><dd>{status.system.culture}</dd></div><div><dt>自动时区</dt><dd>{status.system.autoTimezone ? '已开启（对齐时会关闭）' : '已关闭'}</dd></div>{status.system.geoId != null ? <div><dt>GeoId</dt><dd>{status.system.geoId}</dd></div> : null}</dl><div className="row-actions"><button className="btn" onClick={() => void align()}>备份并对齐系统</button><button className="btn btn-ghost" onClick={() => void run('system-restore')}>恢复原设置</button></div></div></section>
      <section className="panel setting-card"><div className="panel-head"><h2>可信地区</h2></div><div className="setting-content"><p>按国家与州/省校验，同地区换 IP 不拦截。</p><dl className="facts"><div><dt>Claude</dt><dd>{status.apps.claude.trustedRegion || '尚未记录'}</dd></div><div><dt>Codex</dt><dd>{status.apps.codex.trustedRegion || '尚未记录'}</dd></div><div><dt>当前出口</dt><dd>{status.ip ? `${status.ip.region}, ${status.ip.country}` : '无法读取'}</dd></div></dl><button className="btn" disabled={!status.ip || busy === 'trust-region'} onClick={() => void run('trust-region')}>记录当前地区</button></div></section>
      <section className="panel setting-card"><div className="panel-head"><h2>配置与恢复</h2></div><div className="setting-content"><p className="mono proxy-value">{status.proxy.configuredUrl}</p><p className="meta">后台心跳 {formatDateTime(status.connectionGuard.lastHeartbeat)}</p><div className="row-actions"><button className="btn" onClick={() => void run('proxy-ensure')}>立即巡检代理</button><button className="btn btn-ghost" onClick={() => void run('proxy-restore')}>恢复接管前代理</button></div><div className="row-actions"><button className="btn" onClick={() => void window.aiguard.openPath('config')}><Icon name="settings" />打开配置</button><button className="btn btn-ghost" onClick={() => void window.aiguard.openPath('data')}><Icon name="folder" />数据目录</button></div></div></section>
    </div>
    <div className="quiet-note">环境一致性用于降低可控的网络与配置风险。支付渠道、账号共用和服务商规则仍需分别管理。</div>
  </div>;
}
