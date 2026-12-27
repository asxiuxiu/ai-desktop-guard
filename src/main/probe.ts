import type { DnsInfo, FraudInfo, GuardConfig, IpInfo } from '../shared/types';
import { curl, testTcp, jsonParse } from './process';
import type { Store } from './store';

export interface EnvironmentProbe {
  proxyOk: boolean; proxyUrl: string; ip: IpInfo | null; fraud: FraudInfo | null;
  dns: DnsInfo | null; skew: number | null; direct: IpInfo | null; cached: boolean;
}

const endpoints = [
  { source: 'ipwho', url: 'https://ipwho.is/' },
  { source: 'ipapi', url: 'http://ip-api.com/json/?fields=status,message,country,countryCode,regionName,city,timezone,isp,org,query' },
  { source: 'ipinfo', url: 'https://ipinfo.io/json' },
];
// Only measure AI domains: generic domains like www.cloudflare.com may be routed to non-AI exits by Clash rules.
const traceEndpoints = ['https://chatgpt.com/cdn-cgi/trace', 'https://claude.ai/cdn-cgi/trace'];

function text(value: unknown, keys: string[] = []): string {
  if (value && typeof value === 'object') {
    const record = value as Record<string, unknown>;
    for (const key of keys) if (typeof record[key] === 'string' || typeof record[key] === 'number') return String(record[key]);
    return '';
  }
  return value == null ? '' : String(value);
}

export function parseIp(source: string, raw: string): IpInfo | null {
  try {
    const data = JSON.parse(raw) as Record<string, unknown>;
    if (data.success === false || data.status === 'fail') return null;
    const country = String(data.countryCode ?? data.country_code ?? data.country ?? '');
    const ip = String(data.ip ?? data.query ?? '');
    if (!ip || !country || country.length > 2 && source !== 'ipinfo') return null;
    return {
      ip, country: country.toUpperCase(), countryName: text(data.country ?? data.country_name),
      region: text(data.region ?? data.regionName), city: text(data.city),
      timezone: text(data.timezone, ['id', 'name', 'timezone']), org: text(data.org ?? data.isp ?? data.connection, ['name', 'org', 'isp', 'asn']),
      source,
    };
  } catch { return null; }
}

export function parseTrace(raw: string): { ip: string; country: string } | null {
  const values = Object.fromEntries(raw.split(/\r?\n/).flatMap(line => {
    const separator = line.indexOf('=');
    return separator > 0 ? [[line.slice(0, separator), line.slice(separator + 1)]] : [];
  }));
  return values.ip && /^[A-Z]{2}$/.test(values.loc ?? '') ? { ip: values.ip, country: values.loc } : null;
}

async function geoByIp(ip: string, proxy: string | undefined, timeout: number): Promise<IpInfo | null> {
  const geoTimeout = Math.max(2, Math.min(timeout, 4));
  try {
    return await Promise.any(endpoints.map(async endpoint => {
      const url = new URL(endpoint.url);
      if (endpoint.source === 'ipinfo') url.pathname = `/${encodeURIComponent(ip)}/json`;
      else url.pathname = `${url.pathname.replace(/\/$/, '')}/${encodeURIComponent(ip)}`;
      const info = parseIp(endpoint.source, await curl(url.toString(), proxy ? { proxy, timeout: geoTimeout } : { direct: true, timeout: geoTimeout }));
      if (!info || info.ip !== ip) throw new Error(`${endpoint.source} 未返回出口 ${ip} 的地区信息`);
      return { ...info, source: `${endpoint.source}/trace` };
    }));
  } catch { return null; }
}

async function traceIp(proxy: string, timeout: number): Promise<IpInfo | null> {
  const traceTimeout = Math.max(3, Math.min(timeout, 8));
  let trace: { ip: string; country: string } | null = null;
  try {
    trace = await Promise.any(traceEndpoints.map(async url => {
      const parsed = parseTrace(await curl(url, { proxy, timeout: traceTimeout }));
      if (!parsed) throw new Error('无效的 Cloudflare trace 响应');
      return parsed;
    }));
  } catch { return null; }
  if (!trace) return null;
  return geoByIp(trace.ip, proxy, timeout);
}

export async function firstIp(proxy?: string, direct = false, timeout = 8): Promise<IpInfo | null> {
  if (proxy && !direct) {
    const traced = await traceIp(proxy, timeout);
    if (traced) return traced;
  }
  try {
    return await Promise.any(endpoints.map(async endpoint => {
      const info = parseIp(endpoint.source, await curl(endpoint.url, { proxy, direct, timeout: Math.min(timeout, 6) }));
      if (!info) throw new Error(`${endpoint.source} 未返回有效出口信息`);
      return info;
    }));
  } catch { return null; }
}

async function fraudInfo(ip: string, proxy: string): Promise<FraudInfo | null> {
  const [api, scam] = await Promise.allSettled([
    curl(`http://ip-api.com/json/${encodeURIComponent(ip)}?fields=status,proxy,hosting,isp,org`, { proxy, timeout: 5 }),
    curl(`https://scamalytics.com/ip/${encodeURIComponent(ip)}`, { proxy, timeout: 6 }),
  ]);
  const apiData = api.status === 'fulfilled' ? jsonParse<Record<string, unknown>>(api.value, {}) : {};
  const scamText = scam.status === 'fulfilled' ? scam.value : '';
  const scoreText = scamText.match(/Fraud Score:\s*(?:<[^>]+>\s*)*(\d+)/i)?.[1] ?? scamText.match(/"score"\s*:\s*"?(\d+)/i)?.[1];
  if (api.status === 'rejected' && !scoreText) return null;
  return { score: scoreText ? Number(scoreText) : null, hosting: typeof apiData.hosting === 'boolean' ? apiData.hosting : null, proxyFlag: typeof apiData.proxy === 'boolean' ? apiData.proxy : null, isp: String(apiData.isp ?? apiData.org ?? '') };
}

async function dnsInfo(proxy: string): Promise<DnsInfo | null> {
  try {
    const data = JSON.parse(await curl('https://edns.ip-api.com/json', { proxy, timeout: 6, follow: true })) as Record<string, unknown>;
    const dns = (data.dns ?? data) as Record<string, unknown>;
    const ip = String(dns.ip ?? ''); const geo = String(dns.geo ?? '');
    return ip ? { ip, geo, country: String(dns.countryCode ?? dns.country ?? '') } : null;
  } catch { return null; }
}

async function clockSkew(): Promise<number | null> {
  try {
    return await Promise.any(['https://www.cloudflare.com/', 'https://www.baidu.com/'].map(async url => {
      const headers = await curl(url, { direct: true, headersOnly: true, timeout: 4 });
      const date = headers.match(/^Date:\s*(.+)$/im)?.[1];
      const skew = date ? Math.round((Date.parse(date) - Date.now()) / 1000) : NaN;
      if (!Number.isFinite(skew)) throw new Error('无有效 Date 响应头');
      return skew;
    }));
  } catch { return null; }
}

export async function probeEnvironment(store: Store, config: GuardConfig, proxyUrl: string, maxAge = 0): Promise<EnvironmentProbe> {
  const cached = store.readJson<(EnvironmentProbe & { at?: string }) | null>('probe-cache.json', null);
  if (cached?.at && maxAge > 0 && Date.now() - Date.parse(cached.at) < maxAge * 1000 && cached.proxyUrl === proxyUrl) return { ...cached, cached: true };
  const url = new URL(proxyUrl);
  const proxyOk = await testTcp(url.hostname, Number(url.port), 1800);
  const ipPromise = proxyOk ? firstIp(proxyUrl, false, 6) : Promise.resolve(null);
  const fraudPromise = proxyOk ? ipPromise.then(ip => ip ? fraudInfo(ip.ip, proxyUrl) : null) : Promise.resolve(null);
  const [ip, direct, dns, skew, fraud] = await Promise.all([
    ipPromise,
    firstIp(undefined, true, 3),
    proxyOk ? dnsInfo(proxyUrl) : null,
    proxyOk ? clockSkew() : null,
    fraudPromise,
  ]);
  const probe: EnvironmentProbe = { proxyOk, proxyUrl, ip, fraud, dns, skew, direct, cached: false };
  store.writeJson('probe-cache.json', { ...probe, at: new Date().toISOString() });
  return probe;
}
