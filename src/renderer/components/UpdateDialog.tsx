import { useEffect, useRef, useState } from 'react';
import type { UpdateCheckResult } from '../../shared/types';
import { Icon } from './Icon';

export function UpdateDialog({ onClose }: { onClose: () => void }) {
  const [info, setInfo] = useState<UpdateCheckResult | null>(null);
  const [error, setError] = useState('');
  const [loading, setLoading] = useState(true);
  const [downloading, setDownloading] = useState(false);
  const [progress, setProgress] = useState(0);
  const [done, setDone] = useState('');
  const dialog = useRef<HTMLDivElement>(null);
  const downloadingRef = useRef(false);
  useEffect(() => { downloadingRef.current = downloading; }, [downloading]);
  useEffect(() => {
    const previous = document.activeElement as HTMLElement | null;
    dialog.current?.querySelector<HTMLButtonElement>('button')?.focus();
    const keydown = (event: KeyboardEvent) => { if (event.key === 'Escape' && !downloadingRef.current) onClose(); };
    document.addEventListener('keydown', keydown);
    const offProgress = window.aiguard.onUpdateProgress(value => setProgress(value.percent));
    void window.aiguard.checkForUpdates().then(setInfo).catch(reason => setError(reason instanceof Error ? reason.message : String(reason))).finally(() => setLoading(false));
    return () => { document.removeEventListener('keydown', keydown); offProgress(); previous?.focus(); };
  }, [onClose]);
  const download = async () => {
    if (!info?.asset) return;
    setDownloading(true); setError(''); setDone(''); setProgress(0);
    try {
      const result = await window.aiguard.downloadUpdate(info.asset.name);
      await window.aiguard.openUpdate(result.fileName);
      setDone('安装包已通过 SHA-512 校验并打开。请按系统安装提示完成更新。');
    } catch (reason) { setError(reason instanceof Error ? reason.message : String(reason)); }
    finally { setDownloading(false); }
  };
  return <div className="modal-overlay" onMouseDown={event => { if (event.target === event.currentTarget && !downloading) onClose(); }}>
    <div className="dialog update-dialog" role="dialog" aria-modal="true" aria-labelledby="update-title" ref={dialog}>
      <div className="update-heading"><div className="dialog-symbol"><Icon name="download" size={22} /></div><div><h2 id="update-title">检查更新</h2><p>从 GitHub Release 获取适合你当前系统的安装包。</p></div><button className="icon-button" aria-label="关闭更新窗口" disabled={downloading} onClick={onClose}><Icon name="close" /></button></div>
      {loading ? <div className="update-loading"><div className="skeleton" /><div className="skeleton" /></div> : null}
      {info ? <><div className="version-compare"><div><span>当前版本</span><strong>v{info.currentVersion}</strong></div><span>→</span><div><span>最新版本</span><strong>v{info.latestVersion}</strong></div></div>{info.available ? <div className="update-available"><span className="status-dot ok" />发现新版本 {info.tagName}，将下载 {info.asset?.name}</div> : <div className="update-current"><Icon name="check" />当前已经是最新版本</div>}<details className="release-notes"><summary>查看更新说明</summary><p>{info.notes}</p></details></> : null}
      {downloading ? <div className="update-progress"><div><span>正在下载并校验</span><strong>{progress}%</strong></div><progress max="100" value={progress} /></div> : null}
      {done ? <div className="hint-bar test-ok">{done}</div> : null}
      {error ? <div className="error-box">{error}<button className="btn btn-sm" onClick={() => void window.aiguard.openReleasePage()}>打开 GitHub Release</button></div> : null}
      <div className="dialog-actions"><button className="btn btn-ghost" onClick={() => void window.aiguard.openReleasePage()}><Icon name="external" />Release 页面</button>{info?.available && info.asset ? <button className="btn btn-primary" disabled={downloading} onClick={() => void download()}><Icon name="download" />{downloading ? '正在更新…' : '下载并打开安装包'}</button> : <button className="btn" disabled={loading || downloading} onClick={() => { setLoading(true); setError(''); void window.aiguard.checkForUpdates().then(setInfo).catch(reason => setError(reason instanceof Error ? reason.message : String(reason))).finally(() => setLoading(false)); }}>重新检查</button>}</div>
    </div>
  </div>;
}
