import { useCallback, useEffect, useMemo, useState } from 'react';
import type { LogEntry } from '../../shared/types';
import { EmptyState } from '../components/Common';
import { Icon } from '../components/Icon';
import { formatDateTime, formatDetail } from '../lib/format';

export function LogsPage() {
  const [logs, setLogs] = useState<LogEntry[]>([]);
  const [query, setQuery] = useState('');
  const [loading, setLoading] = useState(true);
  const load = useCallback(async () => { setLoading(true); setLogs(await window.aiguard.getLogs()); setLoading(false); }, []);
  useEffect(() => { void load(); }, [load]);
  const filtered = useMemo(() => logs.filter(log => `${log.action} ${formatDetail(log.detail)}`.toLowerCase().includes(query.toLowerCase())), [logs, query]);
  return <div className="page logs-page">
    <div className="page-heading"><div><p className="eyebrow">LOCAL AUDIT TRAIL</p><h1>运行日志</h1><p>体检、启动、分流与配置变更均保存在本机。</p></div><div className="row-actions"><button className="btn" onClick={() => void load()}><Icon name="refresh" />刷新</button><button className="btn" onClick={() => void window.aiguard.openPath('logs')}><Icon name="folder" />打开日志目录</button></div></div>
    <section className="panel logs-panel"><div className="logs-toolbar"><label className="search-field"><Icon name="search" size={14} /><input aria-label="搜索日志" placeholder="搜索动作或日志内容" value={query} onChange={event => setQuery(event.target.value)} /></label><span className="meta">{filtered.length} 条记录</span></div><div className="log-list">{loading ? <div className="list-skeleton"><div className="skeleton" /><div className="skeleton" /><div className="skeleton" /></div> : filtered.length ? filtered.map((log, index) => <div className="log-row" key={`${log.at}-${index}`}><time>{formatDateTime(log.at)}</time><span className="log-action" data-action={log.action}>{log.action}</span><p>{formatDetail(log.detail)}</p></div>) : <EmptyState icon="logs" title={query ? '没有匹配日志' : '还没有运行日志'} detail={query ? '尝试其他动作名称或内容。' : '执行体检、启动或分流操作后，记录会显示在这里。'} />}</div></section>
  </div>;
}
