import fs from 'node:fs';
import path from 'node:path';
import type { GuardConfig } from '../shared/types';
import { unique } from '../shared/utils';

export interface RuleSet { direct: string[]; proxy: string[]; suffixes: string[]; custom: string[] }

function readDomains(file: string): string[] {
  try {
    return fs.readFileSync(file, 'utf8').split(/\r?\n/).map(line => line.trim().toLowerCase())
      .filter(line => line && !line.startsWith('#') && !line.startsWith('//'));
  } catch { return []; }
}

export function loadRules(config: GuardConfig, resourceDir = process.env.AIGUARD_RESOURCE_DIR ?? process.cwd()): RuleSet {
  const direct = unique([...config.routing.directDomains, ...readDomains(path.join(resourceDir, 'rules', 'cn-direct.txt')), ...config.routing.customDomains]).sort();
  const proxy = readDomains(path.join(resourceDir, 'rules', 'proxy.txt')).sort();
  const suffixes = readDomains(path.join(resourceDir, 'rules', 'cn-suffixes.txt')).sort();
  return { direct: direct.filter(domain => !proxy.includes(domain)), proxy, suffixes, custom: [...config.routing.customDomains].sort() };
}

function domainMatches(host: string, domain: string): boolean { return host === domain || host.endsWith(`.${domain}`); }
export function routeForHost(hostInput: string, rules: RuleSet): 'DIRECT' | 'PROXY' {
  const host = hostInput.toLowerCase().replace(/\.$/, '');
  if (['localhost', '127.0.0.1', '::1'].includes(host)) return 'DIRECT';
  if (rules.proxy.some(domain => domainMatches(host, domain))) return 'PROXY';
  if (rules.direct.some(domain => domainMatches(host, domain))) return 'DIRECT';
  if (rules.suffixes.some(suffix => host.endsWith(`.${suffix}`))) return 'DIRECT';
  return 'PROXY';
}

export function generatePac(rules: RuleSet, proxyUrl: string): string {
  const proxy = new URL(proxyUrl);
  const address = `${proxy.hostname.includes(':') ? `[${proxy.hostname.replace(/^\[|\]$/g, '')}]` : proxy.hostname}:${proxy.port}`;
  return `// AI Desktop Guard · generated locally\nconst direct = ${JSON.stringify(rules.direct)};\nconst proxied = ${JSON.stringify(rules.proxy)};\nconst suffixes = ${JSON.stringify(rules.suffixes)};\nfunction matches(host, domain) { return host === domain || host.endsWith('.' + domain); }\nfunction FindProxyForURL(url, host) {\n  host = host.toLowerCase().replace(/\\.$/, '');\n  if (host === 'localhost' || host === '127.0.0.1' || host === '::1') return 'DIRECT';\n  for (const domain of proxied) if (matches(host, domain)) return 'PROXY ${address}';\n  for (const domain of direct) if (matches(host, domain)) return 'DIRECT';\n  for (const suffix of suffixes) if (host.endsWith('.' + suffix)) return 'DIRECT';\n  return 'PROXY ${address}';\n}\n`;
}

export function appBypassRules(config: GuardConfig, rules: RuleSet): string[] {
  return unique(['localhost', '127.0.0.1', '::1', ...config.routing.directDomains.flatMap(domain => [domain, `*.${domain}`]), ...rules.custom.flatMap(domain => [domain, `*.${domain}`]), ...rules.suffixes.map(suffix => `*.${suffix}`)]);
}
export function systemBypassRules(config: GuardConfig, rules: RuleSet): string[] {
  return unique(['localhost', '127.0.0.1', '::1', '<local>', ...config.routing.directDomains.flatMap(domain => [domain, `*.${domain}`]), ...rules.custom.flatMap(domain => [domain, `*.${domain}`]), ...rules.suffixes.map(suffix => `*.${suffix}`)]);
}
export function noProxyRules(config: GuardConfig, rules: RuleSet): string[] {
  return unique(['localhost', '127.0.0.1', '::1', ...config.routing.directDomains, ...rules.custom, ...rules.suffixes.map(suffix => `.${suffix}`)]);
}
export function dnsResolverRules(bypass: string[]): string {
  return ['MAP * ~NOTFOUND', ...bypass.filter(rule => rule !== '<local>').map(rule => `EXCLUDE ${rule}`)].join(',');
}
