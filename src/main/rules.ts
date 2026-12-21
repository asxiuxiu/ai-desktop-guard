import fs from 'node:fs';
import path from 'node:path';
import net from 'node:net';
import type { GuardConfig } from '../shared/types';
import { unique } from '../shared/utils';

export interface RuleSet { direct: string[]; proxy: string[]; forcedProxy: string[]; suffixes: string[]; custom: string[]; priorityDirect: string[] }

function readDomains(file: string): string[] {
  try {
    return fs.readFileSync(file, 'utf8').split(/\r?\n/).map(line => line.trim().toLowerCase())
      .filter(line => line && !line.startsWith('#') && !line.startsWith('//'));
  } catch { return []; }
}

export function loadRules(config: GuardConfig, resourceDir = process.env.AIGUARD_RESOURCE_DIR ?? process.cwd()): RuleSet {
  const priorityDirect = readDomains(path.join(resourceDir, 'rules', 'steam-direct.txt')).sort();
  const direct = unique([...priorityDirect, ...config.routing.directDomains, ...readDomains(path.join(resourceDir, 'rules', 'cn-direct.txt')), ...config.routing.customDomains]).sort();
  const proxy = unique([...readDomains(path.join(resourceDir, 'rules', 'proxy.txt')), ...readDomains(path.join(resourceDir, 'rules', 'steam-proxy.txt'))]).sort();
  const forcedProxy = unique([...config.routing.forceProxyDomains, ...proxy.filter(domain => /(?:openai|chatgpt|claude|anthropic|oaistatic|oaiusercontent)/i.test(domain))]).sort();
  const suffixes = readDomains(path.join(resourceDir, 'rules', 'cn-suffixes.txt')).sort();
  return { direct, proxy, forcedProxy, suffixes, custom: [...config.routing.customDomains].sort(), priorityDirect };
}

function domainMatches(host: string, domain: string): boolean { return host === domain || host.endsWith(`.${domain}`); }
export function isLocalHost(hostInput: string): boolean {
  const host = hostInput.toLowerCase().replace(/^\[|\]$/g, '').replace(/\.$/, '');
  if (host === 'localhost' || host.endsWith('.localhost') || host.endsWith('.local') || host.endsWith('.lan') || host.endsWith('.internal')) return true;
  if (net.isIPv6(host)) return host === '::1' || /^(?:fc|fd)/i.test(host) || /^fe[89ab]/i.test(host) || (host.startsWith('::ffff:') && isLocalHost(host.slice(7)));
  if (!net.isIPv4(host)) return false;
  const parts = host.split('.').map(Number);
  return parts[0] === 127 || parts[0] === 10 || (parts[0] === 172 && parts[1] >= 16 && parts[1] <= 31)
    || (parts[0] === 192 && parts[1] === 168) || (parts[0] === 169 && parts[1] === 254)
    || (parts[0] === 100 && parts[1] >= 64 && parts[1] <= 127);
}
export function isForcedProxyHost(hostInput: string, rules: RuleSet): boolean {
  const host = hostInput.toLowerCase().replace(/^\[|\]$/g, '').replace(/\.$/, '');
  return rules.forcedProxy.some(domain => domainMatches(host, domain));
}
export function explicitRouteForHost(hostInput: string, rules: RuleSet): 'DIRECT' | 'PROXY' | null {
  const host = hostInput.toLowerCase().replace(/^\[|\]$/g, '').replace(/\.$/, '');
  if (isLocalHost(host)) return 'DIRECT';
  if (isForcedProxyHost(host, rules)) return 'PROXY';
  if (rules.direct.some(domain => domainMatches(host, domain))) return 'DIRECT';
  if (rules.proxy.some(domain => domainMatches(host, domain))) return 'PROXY';
  if (rules.suffixes.some(suffix => host.endsWith(`.${suffix}`))) return 'DIRECT';
  return null;
}
export function routeForHost(hostInput: string, rules: RuleSet): 'DIRECT' | 'PROXY' {
  return explicitRouteForHost(hostInput, rules) ?? 'PROXY';
}

export function generatePac(rules: RuleSet, proxyUrl: string, adaptiveProxyUrl?: string): string {
  const address = (value: string) => {
    const proxy = new URL(value);
    return `${proxy.hostname.includes(':') ? `[${proxy.hostname.replace(/^\[|\]$/g, '')}]` : proxy.hostname}:${proxy.port}`;
  };
  const upstream = address(proxyUrl);
  const adaptive = adaptiveProxyUrl ? address(adaptiveProxyUrl) : '';
  return `// AI Desktop Guard · generated locally\nconst direct = ${JSON.stringify(rules.direct)};\nconst proxied = ${JSON.stringify(rules.proxy)};\nconst forcedProxy = ${JSON.stringify(rules.forcedProxy)};\nconst suffixes = ${JSON.stringify(rules.suffixes)};\nfunction matches(host, domain) { return host === domain || host.endsWith('.' + domain); }\nfunction local(host) {\n  return host === 'localhost' || host.endsWith('.localhost') || host.endsWith('.local') || host.endsWith('.lan') || host.endsWith('.internal') || host === '::1'\n    || host.startsWith('10.') || host.startsWith('127.') || host.startsWith('192.168.') || host.startsWith('169.254.')\n    || /^172\\.(1[6-9]|2[0-9]|3[01])\\./.test(host) || /^100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\./.test(host)\n    || /^(fc|fd)/i.test(host) || /^fe[89ab]/i.test(host);\n}\nfunction FindProxyForURL(url, host) {\n  host = host.toLowerCase().replace(/^\\[|\\]$/g, '').replace(/\\.$/, '');\n  if (local(host)) return 'DIRECT';\n  for (const domain of forcedProxy) if (matches(host, domain)) return 'PROXY ${upstream}';\n  for (const domain of direct) if (matches(host, domain)) return 'DIRECT';\n  for (const domain of proxied) if (matches(host, domain)) return 'PROXY ${upstream}';\n  for (const suffix of suffixes) if (host.endsWith('.' + suffix)) return 'DIRECT';\n  return 'PROXY ${adaptive || upstream}';\n}\n`;
}

const localBypass = ['localhost', '127.0.0.1', '::1', '<local>', '*.localhost', '*.local', '*.lan', '*.internal', '10.0.0.0/8', '100.64.0.0/10', '172.16.0.0/12', '192.168.0.0/16', '169.254.0.0/16', 'fc00::/7', 'fe80::/10'];
function bypassDomains(config: GuardConfig, rules: RuleSet): string[] {
  return unique([...rules.priorityDirect, ...config.routing.directDomains, ...rules.custom]).filter(domain => !rules.forcedProxy.some(forced => domainMatches(domain, forced) || domainMatches(forced, domain)));
}
export function appBypassRules(config: GuardConfig, rules: RuleSet): string[] {
  return unique([...localBypass, ...bypassDomains(config, rules).flatMap(domain => [domain, `*.${domain}`]), ...rules.suffixes.map(suffix => `*.${suffix}`)]);
}
export function systemBypassRules(config: GuardConfig, rules: RuleSet): string[] {
  return unique([...localBypass, ...bypassDomains(config, rules).flatMap(domain => [domain, `*.${domain}`]), ...rules.suffixes.map(suffix => `*.${suffix}`)]);
}
export function noProxyRules(config: GuardConfig, rules: RuleSet): string[] {
  return unique([...localBypass.filter(item => item !== '<local>'), ...bypassDomains(config, rules), ...rules.suffixes.map(suffix => `.${suffix}`)]);
}
