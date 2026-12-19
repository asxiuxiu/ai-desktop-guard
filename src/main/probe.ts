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

export async function firstIp(proxy?: string, direct = false, timeout = 8): Promise<IpInfo | null> {
  try {
    return await Promise.any(endpoints.map(async endpoint => {
      const info = parseIp(endpoint.source, await curl(endpoint.url, { proxy, direct, timeout }));
      if (!info) throw new Error(`${endpoint.source} 未返回有效出口信息`);
      return info;
    }));
  } catch { return null; }
}

async function fraudInfo(ip: string, proxy: string): Promise<FraudInfo | null> {
  const [api, scam] = await Promise.allSettled([
    curl(`http://ip-api.com/json/${encodeURIComponent(ip)}?fields=status,proxy,hosting,isp,org`, { proxy, timeout: 7 }),
    curl(`https://scamalytics.com/ip/${encodeURIComponent(ip)}`, { proxy, timeout: 8 }),
  ]);
  const apiData = api.status === 'fulfilled' ? jsonParse<Record<string, unknown>>(api.value, {}) : {};
  const scamText = scam.status === 'fulfilled' ? scam.value : '';
  const scoreText = scamText.match(/Fraud Score:\s*(?:<[^>]+>\s*)*(\d+)/i)?.[1] ?? scamText.match(/"score"\s*:\s*"?(\d+)/i)?.[1];
  if (api.status === 'rejected' && !scoreText) return null;
  return { score: scoreText ? Number(scoreText) : null, hosting: typeof apiData.hosting === 'boolean' ? apiData.hosting : null, proxyFlag: typeof apiData.proxy === 'boolean' ? apiData.proxy : null, isp: String(apiData.isp ?? apiData.org ?? '') };
}

async function dnsInfo(proxy: string): Promise<DnsInfo | null> {
  try {
    const data = JSON.parse(await curl('https://edns.ip-api.com/json', { proxy, timeout: 8 })) as Record<string, unknown>;
    const dns = (data.dns ?? data) as Record<string, unknown>;
    const ip = String(dns.ip ?? ''); const geo = String(dns.geo ?? '');
    return ip ? { ip, geo, country: String(dns.countryCode ?? dns.country ?? '') } : null;
  } catch { return null; }
}

async function clockSkew(): Promise<number | null> {
  for (const url of ['https://www.cloudflare.com/', 'https://www.baidu.com/']) {
    try {
      const headers = await curl(url, { direct: true, headersOnly: true, timeout: 5 });
      const date = headers.match(/^Date:\s*(.+)$/im)?.[1];
      if (date) return Math.round((Date.parse(date) - Date.now()) / 1000);
    } catch { /* 尝试下一个时间源。 */ }
  }
  return null;
}

export async function probeEnvironment(store: Store, config: GuardConfig, proxyUrl: string, maxAge = 0): Promise<EnvironmentProbe> {
  const cached = store.readJson<(EnvironmentProbe & { at?: string }) | null>('probe-cache.json', null);
  if (cached?.at && maxAge > 0 && Date.now() - Date.parse(cached.at) < maxAge * 1000 && cached.proxyUrl === proxyUrl) return { ...cached, cached: true };
  const url = new URL(proxyUrl);
  const proxyOk = await testTcp(url.hostname, Number(url.port), 1800);
  const [ip, direct] = await Promise.all([proxyOk ? firstIp(proxyUrl) : null, firstIp(undefined, true, 6)]);
  const [fraud, dns, skew] = await Promise.all([
    proxyOk && ip ? fraudInfo(ip.ip, proxyUrl) : null,
    proxyOk ? dnsInfo(proxyUrl) : null,
    proxyOk ? clockSkew() : null,
  ]);
  const probe: EnvironmentProbe = { proxyOk, proxyUrl, ip, fraud, dns, skew, direct, cached: false };
  store.writeJson('probe-cache.json', { ...probe, at: new Date().toISOString() });
  return probe;
}
