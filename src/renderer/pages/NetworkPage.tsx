import { useEffect, useMemo, useState } from 'react';
import { useGuard } from '../App';
import { Badge, EmptyState, StatusIcon } from '../components/Common';
import { Icon } from '../components/Icon';
import { formatTime } from '../lib/format';

export function NetworkPage() {
  const { status, busy, run, confirm, refresh } = useGuard();
  const [view, setView] = useState<'direct' | 'proxy'>('direct');
  const [query, setQuery] = useState('');
  const [domain, setDomain] = useState('');
  const [proxy, setProxy] = useState(() => new URL(status.proxy.configuredUrl).port);
  useEffect(() => { setProxy(new URL(status.proxy.configuredUrl).port); }, [status.proxy.configuredUrl]);
  const domains = view === 'direct' ? status.routing.domains : status.routing.proxyDomains;
  const routingFallback = status.routing.enabled && !status.routing.effective && status.failover.failOpen;
  const filtered = useMemo(() => domains.filter(item => item.includes(query.trim().toLowerCase())), [domains, query]);
  const custom = new Set(status.routing.customDomains);
  const toggleRouting = async () => {
    if (routingFallback) { await run('proxy-ensure'); return; }
    const enable = !status.routing.enabled;
    if (!await confirm({ title: enable ? '启用智能分流' : '关闭并恢复系统代理', message: enable ? '应用会备份当前系统代理，写入本机 PAC 地址，并让用户代理变量指向固定端口自适应转发器。' : '应用会恢复启用前的系统代理、PAC 与环境变量，不会关闭当前代理客户端。', confirmLabel: enable ? '备份并启用' : '关闭并恢复' })) return;
    await run(enable ? 'route-enable' : 'route-disable');
  };
  const optimize = async () => {
    if (!await confirm({ title: '优化 GitHub 连接', message: '将修改 Git 全局代理和 ~/.ssh/config 中的 github.com 配置。原值会完整备份，之后可以一键恢复。', confirmLabel: '备份并优化' })) return;
    await run('github-optimize');
  };
  return <div className="page network-page">
    <div className="page-heading"><div><p className="eyebrow">ROUTING & RESILIENCE</p><h1>智能分流</h1><p>强制规则优先，其余域名按连接延迟与实际吞吐自动选择直连或代理；所有规则在本机执行。</p></div><div className="row-actions"><button className="btn" disabled={busy === 'proxy-ensure'} onClick={() => void run('proxy-ensure')}><Icon name="refresh" />{busy === 'proxy-ensure' ? '正在巡检…' : '巡检代理'}</button><button className="btn" onClick={() => void refresh()}>刷新</button></div></div>
    <section className="route-hero panel"><div><div className="row"><StatusIcon status={status.routing.effective ? 'PASS' : 'WARN'} /><h2>{routingFallback ? '代理不可用，智能分流暂停' : status.routing.enabled ? status.routing.effective ? '智能分流运行中' : '分流规则需要修复' : '智能分流尚未启用'}</h2><Badge tone={status.routing.effective ? 'ok' : 'neutral'}>{status.routing.enabled ? status.routing.effective ? 'PAC ACTIVE' : 'CHECK' : 'INACTIVE'}</Badge></div><p>{routingFallback ? '没有地区匹配的可信代理。PAC 已暂停，防止海外流量误入不可信出口；请先巡检代理。' : status.routing.enabled ? `${status.routing.pacUrl} · ${status.routing.bypassCount} 条系统兜底规则` : '启用前自动备份；PAC 只绑定 127.0.0.1，不转发局域网流量。'}</p></div><div className="row-actions"><button className="btn" disabled={busy === 'route-test'} onClick={() => void run('route-test')}>{busy === 'route-test' ? '正在真实请求…' : '测试分流'}</button><button className="btn btn-primary" disabled={busy === 'route-enable' || busy === 'route-disable'} onClick={() => void toggleRouting()}>{routingFallback ? '巡检并恢复' : status.routing.enabled ? status.routing.effective ? '关闭智能分流' : '修复分流规则' : '启用智能分流'}</button></div></section>
    <div className="metric-grid network-metrics"><div className="metric panel"><span className="metric-label">HTTP 代理</span><strong>{status.routing.proxyOk ? '可连接' : '不可用'}</strong><p>{status.routing.proxyUrl}</p></div><div className="metric panel"><span className="metric-label">自适应转发端口</span><strong>{status.failover.relayOk ? '运行中' : '未运行'}</strong><p>{status.failover.relayUrl}</p></div><div className="metric panel"><span className="metric-label">出口 IP</span><strong>{status.ip?.country ?? '—'}</strong><p>{status.ip?.ip ?? '无法读取'}</p></div><div className="metric panel"><span className="metric-label">代理巡检</span><strong>{status.failover.enabled ? status.failover.autoSwitch ? '允许自动切换' : '保持当前代理' : '已关闭'}</strong><p>上次 {formatTime(status.failover.lastProbeAt)}</p></div></div>
    <div className="network-layout">
      <section className="panel rules-panel"><div className="panel-head"><div><h2>路由名单</h2><span className="meta">{view === 'direct' ? `${status.routing.domains.length.toLocaleString()} 个直连域名` : `${status.routing.proxyDomains.length.toLocaleString()} 个海外代理域名`}</span></div><div className="segmented"><button data-active={view === 'direct'} onClick={() => setView('direct')}>国内直连</button><button data-active={view === 'proxy'} onClick={() => setView('proxy')}>海外代理</button></div></div>
        <div className="rules-toolbar"><label className="search-field"><Icon name="search" size={14} /><input aria-label="搜索域名" placeholder="搜索当前名单" value={query} onChange={event => setQuery(event.target.value)} /></label>{view === 'direct' ? <form className="domain-form" onSubmit={event => { event.preventDefault(); if (domain.trim()) void run('route-add', { domain }).then(result => { if (result.ok) { setQuery(domain.trim().toLowerCase()); setDomain(''); } }); }}><input className="input" aria-label="自定义直连域名" placeholder="example.com" value={domain} onChange={event => setDomain(event.target.value)} /><button className="btn" disabled={!domain.trim() || busy === 'route-add'}><Icon name="plus" size={14} />添加</button></form> : null}</div>
        <div className="rule-list">{filtered.length ? filtered.slice(0, 100).map(item => <div className="rule-row" key={item}><span className="route-marker" data-route={view} /><code>{item}</code><Badge tone={custom.has(item) ? 'ok' : 'neutral'}>{custom.has(item) ? '自定义' : view === 'direct' ? 'DIRECT' : 'PROXY'}</Badge>{custom.has(item) ? <button className="icon-button" aria-label={`移除 ${item}`} onClick={() => void run('route-remove', { domain: item })}><Icon name="trash" size={14} /></button> : null}</div>) : <EmptyState icon="search" title="没有匹配域名" detail="换一个关键词，或添加新的自定义直连域名。" />}</div>
        {filtered.length > 100 ? <div className="list-footer">显示前 100 条，共 {filtered.length.toLocaleString()} 条匹配结果</div> : null}
      </section>
      <aside className="network-side">
        <section className="panel side-section"><div className="panel-head"><h2>代理端口</h2></div><div className="side-content"><p className="meta">保存后同步到启动参数、分流与容错配置。</p><form className="proxy-form" onSubmit={event => { event.preventDefault(); void run('proxy-save', { proxy }); }}><label>HTTP 代理地址或端口<input className="input mono" value={proxy} onChange={event => setProxy(event.target.value)} /></label><button className="btn" disabled={busy === 'proxy-save'}>保存端口</button></form><dl className="compact-facts"><div><dt>系统代理</dt><dd>{status.routing.systemProxy}</dd></div><div><dt>PAC 服务</dt><dd>{status.routing.pacOk ? '正常' : '未运行'}</dd></div></dl></div></section>
        <section className="panel side-section"><div className="panel-head"><h2>分流自检</h2>{status.routing.lastTest ? <span className="meta">{formatTime(status.routing.lastTest.at)}</span> : null}</div><div className="side-content">{status.routing.lastTest ? <div className="route-results">{status.routing.lastTest.results.map(result => <div key={result.name}><StatusIcon status={result.ok ? 'PASS' : 'FAIL'} /><span>{result.name}</span><Badge tone={result.ok ? 'ok' : 'danger'}>{result.route} · {result.httpCode || '失败'}</Badge><p>{result.detail}</p></div>)}</div> : <><p className="meta">通过真实 HTTP 请求验证规则对应的传输路径。HTTP 403 仍表示传输成功。</p><ul className="route-explanation"><li>Kimi / 百度 / 网易与 UU → DIRECT</li><li>OpenAI / Claude / GitHub → PROXY</li><li>未命中域名 → 实测后自动选择</li></ul></>}</div></section>
      </aside>
    </div>
    <section className="github-section panel"><div className="strip-icon"><Icon name="github" size={22} /></div><div><div className="row"><h2>GitHub 连接优化</h2><Badge tone={status.github.sshOptimized ? 'ok' : 'neutral'}>{status.github.sshOptimized ? '已优化' : '可优化'}</Badge></div><p>{status.github.lastTest?.detail ?? 'HTTPS 走当前代理，SSH 使用 ssh.github.com:443；不修改 hosts 或证书校验。'}</p></div><div className="row-actions"><button className="btn btn-ghost" disabled={!status.github.backupExists} onClick={() => void run('github-restore')}>恢复原配置</button><button className="btn" disabled={busy === 'github-test'} onClick={() => void run('github-test')}>测试</button><button className="btn btn-primary" disabled={busy === 'github-optimize'} onClick={() => void optimize()}>优化并测试</button></div></section>
  </div>;
}
