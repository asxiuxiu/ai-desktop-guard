import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import net from 'node:net';
import type { GuardConfig } from '../shared/types';
import { normalizeProxyUrl } from '../shared/utils';
import { firstIp } from './probe';
import type { Store } from './store';

interface Controller { address: string; secret: string; pipe: boolean }
interface ClashProxy { name: string; type: string; now?: string; all?: string[] }
interface ClashSelection { group: string; previous: string }

function readController(): Controller | null {
  const locations = process.platform === 'darwin'
    ? [path.join(os.homedir(), 'Library', 'Application Support', 'io.github.clash-verge-rev.clash-verge-rev', 'clash-verge.yaml')]
    : [path.join(process.env.APPDATA ?? path.join(os.homedir(), 'AppData', 'Roaming'), 'io.github.clash-verge-rev.clash-verge-rev', 'clash-verge.yaml')];
  for (const file of locations) {
    try {
      const text = fs.readFileSync(file, 'utf8');
      const address = text.match(/^\s*external-controller:\s*["']?([^"'\r\n]+)/m)?.[1]?.trim();
      const secret = text.match(/^\s*secret:\s*["']?([^"'\r\n]*)/m)?.[1]?.trim() ?? '';
      if (address) return { address: address.replace(/^https?:\/\//, ''), secret, pipe: address.includes('pipe') };
    } catch { /* 尝试其他安装位置。 */ }
  }
  return null;
}

function pipeRequest(address: string, method: string, requestPath: string, body: string, secret: string): Promise<string> {
  return new Promise((resolve, reject) => {
    const socket = net.createConnection(address);
    let output = '';
    const timer = setTimeout(() => { socket.destroy(); reject(new Error('Clash 命名管道请求超时')); }, 2500);
    socket.on('connect', () => {
      socket.write(`${method} ${requestPath} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n${secret ? `Authorization: Bearer ${secret}\r\n` : ''}Content-Type: application/json\r\nContent-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`);
    });
    socket.on('data', chunk => { output += chunk.toString(); });
    socket.on('end', () => { clearTimeout(timer); resolve(output.slice(output.indexOf('\r\n\r\n') + 4)); });
    socket.on('error', error => { clearTimeout(timer); reject(error); });
  });
}

async function request(controller: Controller, method: string, requestPath: string, body?: unknown): Promise<unknown> {
  const payload = body === undefined ? '' : JSON.stringify(body);
  if (controller.pipe) {
    const text = await pipeRequest(controller.address, method, requestPath, payload, controller.secret);
    return text ? JSON.parse(text) : {};
  }
  const response = await fetch(`http://${controller.address}${requestPath}`, {
    method, headers: { ...(controller.secret ? { Authorization: `Bearer ${controller.secret}` } : {}), 'Content-Type': 'application/json' },
    body: payload || undefined, signal: AbortSignal.timeout(1800),
  });
  if (!response.ok) throw new Error(`Clash 控制器返回 HTTP ${response.status}`);
  const text = await response.text();
  return text ? JSON.parse(text) : {};
}

export class ClashRescue {
  constructor(private readonly store: Store) {}
  private controllers(): Controller[] {
    const configured = readController();
    const defaults = process.platform === 'win32' ? [{ address: '\\\\.\\pipe\\verge-mihomo', secret: configured?.secret ?? '', pipe: true }] : [];
    return [...(configured ? [configured] : []), { address: process.env.CLASH_EXTERNAL_CONTROLLER ?? '127.0.0.1:9090', secret: configured?.secret ?? '', pipe: false }, ...defaults];
  }
  private async withController<T>(operation: (controller: Controller) => Promise<T>): Promise<T> {
    let lastError: unknown = null;
    for (const controller of this.controllers()) {
      try { return await operation(controller); } catch (error) { lastError = error; }
    }
    throw lastError ?? new Error('没有可用 Clash 控制器');
  }
  async rescue(config: GuardConfig, candidateUrls: string[]): Promise<boolean> {
    let activeController: Controller | null = null;
    let originals: ClashSelection[] = [];
    try {
      const proxies = await this.withController(async controller => {
        const response = await request(controller, 'GET', '/proxies') as { proxies?: Record<string, ClashProxy> };
        return { controller, proxies: response.proxies ?? {} };
      });
      const groups = Object.values(proxies.proxies).filter(proxy => proxy.type === 'Selector' && proxy.now && proxy.all?.length);
      activeController = proxies.controller;
      const pattern = new RegExp(config.failover.clashRegionNodePattern, 'i');
      originals = groups.map(group => ({ group: group.name, previous: group.now! }));
      const trusted = this.store.getState().trustedIps.claude ?? this.store.getState().trustedIps.codex;
      const candidates = candidateUrls.map(normalizeProxyUrl).filter((url): url is string => Boolean(url));
      for (const group of groups.slice(0, 3)) {
        const nodes = group.all!.filter(name => pattern.test(name) && name !== group.now).slice(0, 6);
        for (const node of nodes) {
          await request(proxies.controller, 'PUT', `/proxies/${encodeURIComponent(group.name)}`, { name: node });
          for (const candidate of candidates) {
            const ip = await firstIp(candidate, false, Math.min(7, config.failover.probeTimeoutSec));
            if (ip && ip.country === config.expected.country && ip.timezone === config.expected.timezone && (!trusted?.region || ip.region === trusted.region)) return true;
          }
        }
      }
      await Promise.all(originals.map(selection => request(proxies.controller, 'PUT', `/proxies/${encodeURIComponent(selection.group)}`, { name: selection.previous }).catch(() => null)));
      return false;
    } catch {
      if (activeController) await Promise.all(originals.map(selection => request(activeController!, 'PUT', `/proxies/${encodeURIComponent(selection.group)}`, { name: selection.previous }).catch(() => null)));
      return false;
    }
  }
}
