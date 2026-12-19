import React, { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState } from 'react';
import type { ActionResult, GuardStatus, PageKey, Preferences } from '../shared/types';
import { BrandMark, Icon, type IconName } from './components/Icon';
import { UpdateDialog } from './components/UpdateDialog';
import { ConfirmDialog, type ConfirmOptions } from './components/Common';
import { HomePage } from './pages/HomePage';
import { NetworkPage } from './pages/NetworkPage';
import { DoctorPage } from './pages/DoctorPage';
import { ShieldPage } from './pages/ShieldPage';
import { LogsPage } from './pages/LogsPage';
import { formatTime } from './lib/format';

interface GuardContextValue {
  status: GuardStatus; page: PageKey; setPage: (page: PageKey) => void; busy: string;
  refresh: () => Promise<void>; run: (action: string, payload?: Record<string, unknown>) => Promise<ActionResult>;
  confirm: (options: ConfirmOptions) => Promise<boolean>;
}
const GuardContext = createContext<GuardContextValue | null>(null);
export function useGuard(): GuardContextValue {
  const value = useContext(GuardContext);
  if (!value) throw new Error('Guard context unavailable');
  return value;
}
const nav: Array<{ key: PageKey; label: string; icon: IconName }> = [
  { key: 'home', label: '启动台', icon: 'home' }, { key: 'network', label: '智能分流', icon: 'network' },
  { key: 'doctor', label: '环境体检', icon: 'doctor' }, { key: 'logs', label: '运行日志', icon: 'logs' },
];

export default function App() {
  const [status, setStatus] = useState<GuardStatus | null>(null);
  const [page, setPage] = useState<PageKey>('home');
  const [busy, setBusy] = useState('');
  const [loading, setLoading] = useState(true);
  const [fatal, setFatal] = useState('');
  const [toast, setToast] = useState<{ text: string; ok: boolean } | null>(null);
  const [confirmState, setConfirmState] = useState<ConfirmOptions | null>(null);
  const confirmResolver = useRef<((confirmed: boolean) => void) | null>(null);
  const toastTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const [preferences, setPreferences] = useState<Preferences>({ theme: 'dark', closeToTray: true });
  const [updateOpen, setUpdateOpen] = useState(false);
  const [updateAvailable, setUpdateAvailable] = useState(false);
  useEffect(() => window.aiguard.onUpdateAvailable(() => setUpdateAvailable(true)), []);
  useEffect(() => { document.documentElement.dataset.theme = preferences.theme; }, [preferences.theme]);
  const notify = useCallback((text: string, ok: boolean) => {
    if (toastTimer.current) clearTimeout(toastTimer.current);
    setToast({ text, ok }); toastTimer.current = setTimeout(() => setToast(null), 3600);
  }, []);
  const loadStatus = useCallback(async () => {
    try { setStatus(await window.aiguard.getStatus(true)); setFatal(''); return true; }
    catch (error) { notify(error instanceof Error ? error.message : String(error), false); return false; }
  }, [notify]);
  const refresh = useCallback(async () => {
    setBusy('refresh');
    try {
      if (await loadStatus()) notify('状态已刷新', true);
    } finally { setBusy(''); }
  }, [loadStatus, notify]);
  useEffect(() => {
    let active = true;
    void (async () => {
      try {
        const [snapshot, prefs] = await Promise.all([window.aiguard.getStatus(false), window.aiguard.getPreferences()]);
        if (!active) return;
        setStatus(snapshot); setPreferences(prefs); setLoading(false);
        const fresh = await window.aiguard.getStatus(true);
        if (active) setStatus(fresh);
      } catch (error) { if (active) { setFatal(error instanceof Error ? error.message : String(error)); setLoading(false); } }
    })();
    return () => { active = false; };
  }, []);
  const run = useCallback(async (action: string, payload: Record<string, unknown> = {}) => {
    setBusy(action);
    try {
      const result = await window.aiguard.invoke(action, payload);
      notify(result.message, result.ok);
      await loadStatus();
      return result;
    } catch (error) {
      const result = { ok: false, message: error instanceof Error ? error.message : String(error) };
      notify(result.message, false); return result;
    } finally { setBusy(''); }
  }, [notify, loadStatus]);
  const confirm = useCallback((options: ConfirmOptions) => new Promise<boolean>(resolve => {
    confirmResolver.current = resolve; setConfirmState(options);
  }), []);
  const closeConfirm = useCallback((confirmed: boolean) => {
    setConfirmState(null); confirmResolver.current?.(confirmed); confirmResolver.current = null;
  }, []);
  const closeUpdate = useCallback(() => setUpdateOpen(false), []);
  const toggleTheme = useCallback(async () => {
    const next = { theme: preferences.theme === 'dark' ? 'light' as const : 'dark' as const };
    setPreferences(current => ({ ...current, ...next }));
    await window.aiguard.setPreferences(next);
  }, [preferences.theme]);
  useEffect(() => {
    const keydown = (event: KeyboardEvent) => {
      if (!(event.metaKey || event.ctrlKey) || event.altKey) return;
      const index = Number(event.key) - 1;
      const targets: PageKey[] = ['home', 'network', 'doctor', 'logs', 'shield'];
      if (index >= 0 && index < targets.length) { event.preventDefault(); setPage(targets[index]); }
    };
    window.addEventListener('keydown', keydown);
    return () => window.removeEventListener('keydown', keydown);
  }, []);
  const context = useMemo(() => status ? { status, page, setPage, busy, refresh, run, confirm } : null, [status, page, busy, refresh, run, confirm]);
  const health = status ? status.health.fail ? { text: `${status.health.fail} 项阻断`, tone: 'danger' } : status.health.warn ? { text: `${status.health.warn} 项提醒`, tone: 'warn' } : { text: '环境稳定', tone: 'ok' } : { text: '正在连接', tone: 'neutral' };
  return <div className="shell" data-platform={window.aiguard.platform}>
    <header className="topbar">
      <div className="brand"><BrandMark size={21} /><span>AI 环境守卫</span><span className="brand-tag">GUARD</span></div>
      <span className="topbar-divider" />
      <span className="topbar-context">{nav.find(item => item.key === page)?.label ?? (page === 'shield' ? '防护设置' : '')}</span>
      <div className="topbar-spacer" />
      {status ? <span className="topbar-health" data-tone={health.tone}><span className="status-dot" />{health.text}</span> : null}
      <button className="icon-button update-button" data-available={updateAvailable} aria-label="检查更新" title="检查 GitHub 更新" onClick={() => setUpdateOpen(true)}><Icon name="download" /></button>
      <button className="icon-button" aria-label="切换明暗主题" title="切换明暗主题" onClick={() => void toggleTheme()}><Icon name={preferences.theme === 'dark' ? 'sun' : 'moon'} /></button>
      <button className="icon-button" aria-label="刷新状态" title="刷新状态" disabled={busy === 'refresh'} onClick={() => void refresh()}><Icon name="refresh" /></button>
    </header>
    <div className="shell-body">
      <nav className="rail" aria-label="主导航">
        <div className="rail-main">{nav.map((item, index) => <button key={item.key} className="rail-item" data-active={page === item.key} aria-current={page === item.key ? 'page' : undefined} aria-label={item.label} onClick={() => setPage(item.key)}><Icon name={item.icon} size={20} /><span>{item.label}<kbd>⌘{index + 1}</kbd></span></button>)}</div>
        <button className="rail-item" data-active={page === 'shield'} aria-current={page === 'shield' ? 'page' : undefined} aria-label="防护设置" onClick={() => setPage('shield')}><Icon name="settings" size={20} /><span>防护设置<kbd>⌘5</kbd></span></button>
      </nav>
      <div className="shell-content">
        {loading ? <div className="loading-state"><BrandMark size={42} /><div className="skeleton skeleton-title" /><div className="skeleton skeleton-line" /></div> : fatal ? <div className="fatal"><Icon name="error" size={30} /><h1>无法连接本地守卫服务</h1><p>{fatal}</p><button className="btn btn-primary" onClick={() => window.location.reload()}>重新连接</button></div> : context ? <GuardContext.Provider value={context}>
          <main className="main" tabIndex={-1}>{page === 'home' ? <HomePage /> : page === 'network' ? <NetworkPage /> : page === 'doctor' ? <DoctorPage /> : page === 'shield' ? <ShieldPage /> : <LogsPage />}</main>
        </GuardContext.Provider> : null}
      </div>
    </div>
    <footer className="statusbar"><span><span className={`status-dot ${status?.connectionGuard.running ? 'ok' : ''}`} />{status?.connectionGuard.running ? '后台守护运行中' : '本地数据已保存'}</span><span className="statusbar-platform">{status?.platform === 'darwin' ? 'macOS' : 'Windows'}</span><span>上次检测 {formatTime(status?.generatedAt)}</span></footer>
    {toast ? <div className="toast" role="status" data-ok={toast.ok}><Icon name={toast.ok ? 'check' : 'warning'} /><span>{toast.text}</span><button aria-label="关闭通知" onClick={() => setToast(null)}><Icon name="close" size={14} /></button></div> : null}
    {confirmState ? <ConfirmDialog options={confirmState} onClose={closeConfirm} /> : null}
    {updateOpen ? <UpdateDialog onClose={closeUpdate} /> : null}
  </div>;
}
