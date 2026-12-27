import type { GuardConfig } from '../shared/types';
import { normalizeProxyUrl, unique } from '../shared/utils';

export const defaultClashProxy = 'http://127.0.0.1:7897';
export const localNoProxy = 'localhost,127.0.0.1,::1';

export function normalizeProxyInput(input: string): string {
  const raw = input.trim();
  const value = /^\d+$/.test(raw) ? `http://127.0.0.1:${raw}` : raw;
  const proxy = normalizeProxyUrl(value);
  if (!proxy) throw new Error('请输入有效的本机 HTTP 代理地址或端口，例如 7897 或 http://127.0.0.1:7897。');
  return proxy;
}

export function proxyUrl(config: GuardConfig): string {
  return normalizeProxyUrl(config.proxy.url) ?? defaultClashProxy;
}

export function buildLaunchArgs(config: GuardConfig): string[] {
  const extraSwitches = config.launch.extraSwitches.filter(item =>
    item !== '--dns-prefetch-disable' &&
    !item.startsWith('--host-resolver-rules=') &&
    !item.startsWith('--proxy-server=') &&
    !item.startsWith('--proxy-bypass-list='),
  );
  return [
    `--proxy-server=${proxyUrl(config)}`,
    `--proxy-bypass-list=${unique(localNoProxy.split(',')).join(';')}`,
    '--dns-prefetch-disable',
    ...extraSwitches,
  ];
}
