export function formatTime(value: string | null | undefined): string {
  if (!value) return '尚未检测';
  try { return new Intl.DateTimeFormat('zh-CN', { hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false }).format(new Date(value)); }
  catch { return '未知时间'; }
}
export function formatDateTime(value: string | null | undefined): string {
  if (!value) return '—';
  try { return new Intl.DateTimeFormat('zh-CN', { month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false }).format(new Date(value)); }
  catch { return '—'; }
}
export function formatDetail(value: Record<string, unknown>): string {
  return Object.entries(value).map(([key, item]) => `${key}=${typeof item === 'object' ? JSON.stringify(item) : String(item)}`).join(' · ') || '无附加信息';
}
