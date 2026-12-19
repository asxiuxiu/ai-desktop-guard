import { useGuard } from '../App';
import { Badge, StatusIcon } from '../components/Common';
import { Icon } from '../components/Icon';
import { formatTime } from '../lib/format';
import { repairApp } from '../lib/repair';

export function DoctorPage() {
  const { status, busy, refresh, run, confirm } = useGuard();
  return <div className="page doctor-page">
    <div className="page-heading"><div><p className="eyebrow">ENVIRONMENT REPORT</p><h1>环境体检</h1><p>同地区换 IP 自动通过；跨国家或州/省时才需要确认。</p></div><div className="row-actions"><span className="meta">更新于 {formatTime(status.generatedAt)}</span><button className="btn btn-primary" disabled={busy === 'refresh'} onClick={() => void refresh()}><Icon name="refresh" />{busy === 'refresh' ? '正在检测…' : '重新检测'}</button></div></div>
    <div className="doctor-summary panel"><div><span className="summary-number" data-tone={status.health.fail ? 'danger' : 'ok'}>{status.health.fail}</span><span>阻断项</span></div><div><span className="summary-number" data-tone={status.health.warn ? 'warn' : 'ok'}>{status.health.warn}</span><span>提醒项</span></div><p>{status.health.fail ? '启动会被阻止，先处理标为“失败”的项目。' : '当前没有启动阻断；提醒项可逐项核对。'}</p></div>
    <div className="doctor-grid">{(['claude', 'codex'] as const).map(key => { const app = status.apps[key]; return <section className="panel doctor-card" key={key}><div className="panel-head"><div className="row"><h2>{app.name}</h2><Badge tone={!app.installed ? 'neutral' : app.failures ? 'danger' : app.warnings ? 'warn' : 'ok'}>{app.installed ? app.failures ? `${app.failures} 失败` : app.warnings ? `${app.warnings} 提醒` : '全部通过' : '未安装 · 可选'}</Badge></div><div className="row-actions"><span className="meta">{app.installed ? `v${app.version} · ${app.running ? '运行中' : '未运行'}` : '不影响当前环境'}</span>{app.failures || !app.installed ? <button className="btn btn-sm" disabled={busy === 'repair'} onClick={() => void repairApp(app, confirm, run)}>{app.installed ? '一键修复' : '获取应用'}</button> : null}</div></div><div className="check-list">{app.checks.map((item, index) => <div className="check-row" key={`${item.name}-${index}`}><StatusIcon status={item.status} /><div><div className="check-title"><strong>{item.name}</strong><span data-status={item.status}>{item.status === 'PASS' ? '通过' : item.status === 'FAIL' ? '失败' : item.status === 'WARN' ? '提醒' : '信息'}</span></div><p>{item.detail}</p></div></div>)}</div></section>; })}</div>
  </div>;
}
