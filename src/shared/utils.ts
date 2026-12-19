import type { IpInfo } from './types';

const domainPattern = /^(?=.{1,253}$)([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;

export function normalizeDomain(input: string): string {
  let value = input.trim().toLowerCase();
  if (!value) throw new Error('请输入域名。');
  if (/^https?:\/\//.test(value)) {
    try { value = new URL(value).hostname; } catch { throw new Error('域名格式无效。'); }
  }
  value = value.replace(/^\*\./, '').replace(/^\.+/, '').replace(/\.$/, '');
  if (!domainPattern.test(value)) throw new Error('请输入纯域名，例如 example.com，不要包含路径或空格。');
  return value;
}

export function normalizeProxyUrl(input: string): string | null {
  let value = input.trim();
  if (!value) return null;
  if (!/^[a-z]+:\/\//i.test(value)) {
    const http = value.match(/(?:^|;)http=([^;]+)/i);
    value = http?.[1] ?? value;
    value = `http://${value}`;
  }
  try {
    const url = new URL(value);
    if (!['http:', 'https:'].includes(url.protocol) || !['127.0.0.1', 'localhost', '::1'].includes(url.hostname.replace(/^\[|\]$/g, ''))) return null;
    if (!url.port || Number(url.port) < 1 || Number(url.port) > 65535) return null;
    const host = url.hostname.includes(':') ? `[${url.hostname.replace(/^\[|\]$/g, '')}]` : url.hostname;
    return `${url.protocol}//${host}:${url.port}`;
  } catch { return null; }
}

export function regionKey(ip: Pick<IpInfo, 'country' | 'region'> | null): string {
  if (!ip?.country) return '';
  return ip.region ? `${ip.country}|${ip.region}` : ip.country;
}
export function regionName(ip: Pick<IpInfo, 'country' | 'region'> | null): string {
  if (!ip) return '未知地区';
  return ip.region ? `${ip.region}, ${ip.country}` : ip.country;
}
export function normalizeLocale(value: string): string { return value.trim().replace(/_/g, '-'); }
export function unique<T>(values: T[]): T[] { return [...new Set(values)]; }
export function delay(ms: number): Promise<void> { return new Promise(resolve => setTimeout(resolve, ms)); }
export function formatError(error: unknown): string { return error instanceof Error ? error.message : String(error); }
