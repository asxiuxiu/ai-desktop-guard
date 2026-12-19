import type { AppStatus } from '../../shared/types';
import { useGuard } from '../App';
import { Badge, StatusIcon } from '../components/Common';
import { BrandMark, Icon } from '../components/Icon';
import { formatTime } from '../lib/format';
import { repairApp } from '../lib/repair';

function AppCard({ app }: { app: AppStatus }) {
  const { busy, run, confirm, setPage } = useGuard();
  const repair = () => repairApp(app, confirm, run);
  const launch = async () => {
    let closeRunning = false; let acceptNewRegion = false;
    if (app.running) {
      closeRunning = await confirm({ title: `重启 ${app.name}`, message: `检测到 ${app.running} 个主进程。只有重新启动，当前代理与隐私参数才会应用到新实例。`, confirmLabel: `关闭并重启 ${app.name}` });
      if (!closeRunning) return;
    }
    if (app.regionChanged) {
      acceptNewRegion = await confirm({ title: '确认新的出口地区', message: `当前出口与上次可信地区不同。继续后会把当前国家与州/省记录为 ${app.name} 的新基线。`, confirmLabel: '信任当前地区并启动' });
      if (!acceptNewRegion) return;
    }
    await run('launch', { app: app.key, closeRunning, acceptNewRegion });
  };
  const tone = !app.installed ? 'neutral' : app.failures ? 'danger' : app.warnings || app.regionChanged ? 'warn' : 'ok';
  const stateStatus = !app.installed ? 'INFO' as const : app.failures ? 'FAIL' as const : app.warnings ? 'WARN' as const : 'PASS' as const;
  return <section className="app-card panel" data-app={app.key}>
    <div className="app-card-head"><div className="app-symbol">{app.key === 'claude' ? <BrandMark size={26} /> : <span className="codex-symbol">›_</span>}</div><div><h2>{app.name}</h2><span className="meta">{app.installed ? `版本 ${app.version}` : '未安装 · 可选'}</span></div><Badge tone={tone}>{!app.installed ? '未安装' : app.running ? '运行中' : app.regionChanged ? '地区已变化' : app.failures ? `${app.failures} 项阻断` : '可检查启动'}</Badge></div>
    <div className="app-state"><StatusIcon status={stateStatus} /><div><strong>{!app.installed ? '未安装，可按需获取' : app.running ? `${app.running} 个主进程正在运行` : app.regionChanged ? '启动前需要确认地区' : app.failures ? '有项目需要处理' : '代理与隐私参数已就绪'}</strong><p>{!app.installed ? '不影响其他应用与当前代理保护，需要使用时再安装。' : app.error ?? (app.failures ? '可自动巡检代理、修复分流并重新体检' : app.running ? '重启后才会应用新的启动参数' : '同地区 IP 可变化，跨地区启动需确认')}</p></div></div>
    <div className="app-actions"><button className={`btn${app.installed ? ' btn-primary' : ''}`} disabled={busy === 'launch' || busy === 'repair'} onClick={() => { if (!app.installed || app.failures) void repair(); else void launch(); }}><Icon name={!app.installed ? 'external' : app.failures ? 'doctor' : 'play'} size={14} />{busy === 'repair' ? '正在修复…' : busy === 'launch' ? '正在检查…' : !app.installed ? `获取 ${app.name}` : app.failures ? `一键修复 ${app.name}` : app.running ? `重启 ${app.name}` : `启动 ${app.name}`}</button><button className="btn btn-ghost" onClick={() => setPage('doctor')}>查看检查<span aria-hidden="true">→</span></button></div>
  </section>;
}

export function HomePage() {
  const { status, busy, run, refresh, setPage } = useGuard();
  const hero = !status.proxy.ok ? status.failover.failOpen ? { title: '已进入直连兜底', text: '可信代理暂时不可用；受保护应用仍由断线守护约束。', status: 'WARN' as const } : { title: '当前代理不可用', text: '先启动代理客户端或执行自动巡检，再检查启动环境。', status: 'FAIL' as const } : status.health.fail ? { title: '环境还有阻断项', text: `发现 ${status.health.fail} 项需要处理的问题，启动前请先核对体检报告。`, status: 'FAIL' as const } : { title: '环境处于受控状态', text: '代理链路、地区策略与本地守护使用同一份实时状态。', status: 'PASS' as const };
  const tiles = [
    { label: 'AI 代理链路', value: status.proxy.ok ? status.failover.activeTool : status.failover.failOpen ? '直连兜底' : '不可用', detail: status.proxy.ok ? status.proxy.url : status.failover.reason, tone: status.proxy.ok ? 'ok' : 'warn' },
    { label: '出口地区', value: status.ip ? `${status.ip.region}, ${status.ip.country}` : '无法读取', detail: status.ip?.ip ?? '检查代理出口后显示', tone: status.ip ? 'ok' : 'warn' },
    { label: '智能分流', value: status.routing.enabled ? status.routing.effective ? '运行中' : status.failover.failOpen ? '直连兜底' : '待修复' : '未启用', detail: `${status.routing.domains.length.toLocaleString()} 域名 · ${status.routing.suffixes.length} 后缀`, tone: status.routing.effective ? 'ok' : 'neutral' },
    { label: 'DNS 出口', value: status.dns ? '已检测' : '未返回', detail: status.dns ? `${status.dns.ip} · ${status.dns.geo}` : '在环境体检中重新检测', tone: status.dns ? 'ok' : 'warn' },
  ];
  return <div className="page home-page">
    <div className="page-heading"><div><p className="eyebrow">LOCAL AI WORKSPACE</p><h1>启动台</h1><p>在一个工作台核对代理、地区与应用守护状态。</p></div><button className="btn" disabled={busy === 'refresh'} onClick={() => void refresh()}><Icon name="refresh" />{busy === 'refresh' ? '正在刷新…' : '刷新状态'}</button></div>
    <section className="environment-hero panel"><div className="hero-copy"><div className="hero-label"><StatusIcon status={hero.status} /><span>{hero.status === 'PASS' ? '受保护网络' : '需要检查环境'}</span><span className="meta">更新于 {formatTime(status.generatedAt)}</span></div><h2>{hero.title}</h2><p>{hero.text}</p><div className="hero-tags"><Badge tone={hero.status === 'PASS' ? 'ok' : hero.status === 'FAIL' ? 'danger' : 'warn'}>{status.failover.failOpen ? 'DIRECT FALLBACK' : status.failover.mode === 'proxy' ? 'PROXY' : 'UNKNOWN'}</Badge><span>{status.ip ? `${status.ip.city || status.ip.region} · ${status.ip.timezone}` : '出口地区未知'}</span></div></div><div className="hero-mark"><BrandMark size={88} /></div></section>
    <div className="app-grid"><AppCard app={status.apps.claude} /><AppCard app={status.apps.codex} /></div>
    <div className="section-title"><h2>环境一览</h2><span className="meta">真实探测结果，不使用演示状态</span></div>
    <div className="metric-grid">{tiles.map(tile => <div className="metric panel" key={tile.label}><div className="metric-label"><span className="status-dot" data-tone={tile.tone} />{tile.label}</div><strong title={tile.value}>{tile.value}</strong><p title={tile.detail}>{tile.detail}</p></div>)}</div>
    <section className="github-strip panel"><div className="strip-icon"><Icon name="github" size={22} /></div><div><h2>GitHub 连接优化</h2><p>{status.github.sshOptimized ? 'HTTPS 与 SSH 443 已配置为当前代理通道' : '统一配置 Git HTTPS 代理与 SSH 443，可随时恢复原配置'}</p></div><Badge tone={status.github.sshOptimized ? 'ok' : 'neutral'}>{status.github.sshOptimized ? '已优化' : '可优化'}</Badge><button className="btn" disabled={busy === 'github-optimize'} onClick={() => void run('github-optimize')}>{busy === 'github-optimize' ? '正在优化并测试…' : '优化并测试'}</button></section>
    <div className="home-footer"><button className="btn btn-primary" onClick={() => setPage('doctor')}><Icon name="doctor" />打开环境体检</button><button className="btn" onClick={() => setPage('network')}>管理智能分流</button><span className="spacer" /><button className="btn btn-ghost" onClick={() => setPage('logs')}>查看运行日志 →</button></div>
  </div>;
}
