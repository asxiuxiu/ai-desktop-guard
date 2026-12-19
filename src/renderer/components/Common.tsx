import { useEffect, useRef, type ReactNode } from 'react';
import type { CheckLevel } from '../../shared/types';
import { Icon } from './Icon';

export function StatusIcon({ status, size = 15 }: { status: CheckLevel; size?: number }) {
  const name = status === 'PASS' ? 'check' : status === 'FAIL' ? 'error' : status === 'WARN' ? 'warning' : 'info';
  return <span className="status-icon" data-status={status}><Icon name={name} size={size} /></span>;
}
export function Badge({ children, tone = 'neutral' }: { children: ReactNode; tone?: 'neutral' | 'ok' | 'warn' | 'danger' }) {
  return <span className="badge" data-tone={tone}>{children}</span>;
}
export function Toggle({ checked, onChange, label, disabled }: { checked: boolean; onChange: (checked: boolean) => void; label: string; disabled?: boolean }) {
  return <button type="button" role="switch" aria-checked={checked} aria-label={label} className="toggle" data-checked={checked} disabled={disabled} onClick={() => onChange(!checked)}><span /></button>;
}
export interface ConfirmOptions { title: string; message: string; confirmLabel?: string; danger?: boolean }
export function ConfirmDialog({ options, onClose }: { options: ConfirmOptions; onClose: (confirmed: boolean) => void }) {
  const dialog = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const previous = document.activeElement as HTMLElement | null;
    dialog.current?.querySelector<HTMLButtonElement>('.btn-primary')?.focus();
    const keydown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') { event.preventDefault(); onClose(false); }
      if (event.key === 'Tab') {
        const controls = Array.from(dialog.current?.querySelectorAll<HTMLButtonElement>('button') ?? []);
        const first = controls[0]; const last = controls.at(-1);
        if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last?.focus(); }
        else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first?.focus(); }
      }
    };
    document.addEventListener('keydown', keydown);
    return () => { document.removeEventListener('keydown', keydown); previous?.focus(); };
  }, [onClose]);
  return <div className="modal-overlay" role="presentation" onMouseDown={event => { if (event.target === event.currentTarget) onClose(false); }}>
    <div className="dialog" role="dialog" aria-modal="true" aria-labelledby="confirm-title" ref={dialog}>
      <div className="dialog-symbol"><Icon name={options.danger ? 'warning' : 'shield'} size={22} /></div>
      <div><h2 id="confirm-title">{options.title}</h2><p>{options.message}</p></div>
      <div className="dialog-actions"><button className="btn" onClick={() => onClose(false)}>取消</button><button className={options.danger ? 'btn btn-danger-solid' : 'btn btn-primary'} onClick={() => onClose(true)}>{options.confirmLabel ?? '继续'}</button></div>
    </div>
  </div>;
}
export function EmptyState({ icon, title, detail }: { icon: 'search' | 'logs' | 'doctor'; title: string; detail: string }) {
  return <div className="empty"><Icon name={icon} size={28} /><h3>{title}</h3><p>{detail}</p></div>;
}
