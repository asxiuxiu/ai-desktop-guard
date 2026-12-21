import http from 'node:http';
import net from 'node:net';
import type { Store } from './store';
import { normalizeProxyUrl } from '../shared/utils';
import { explicitRouteForHost, loadRules } from './rules';

interface Upstream { host: string; port: number }
type Route = 'DIRECT' | 'PROXY';
interface RouteSample { latencyMs: number; bytesPerSecond: number; samples: number; updatedAt: string }
type HostSamples = Partial<Record<Route, RouteSample>>;

export function preferredRoute(samples: HostSamples): Route | null {
  if (samples.DIRECT && samples.PROXY) {
    const directSpeed = samples.DIRECT.bytesPerSecond;
    const proxySpeed = samples.PROXY.bytesPerSecond;
    if (directSpeed > 0 && proxySpeed > 0 && Math.abs(directSpeed - proxySpeed) / Math.max(directSpeed, proxySpeed) > 0.15) {
      return directSpeed > proxySpeed ? 'DIRECT' : 'PROXY';
    }
    return samples.DIRECT.latencyMs <= samples.PROXY.latencyMs ? 'DIRECT' : 'PROXY';
  }
  if (samples.DIRECT) return 'PROXY';
  if (samples.PROXY) return 'DIRECT';
  return null;
}

function connectTcp(host: string, port: number, timeout = 6000): Promise<net.Socket> {
  return new Promise((resolve, reject) => {
    const socket = net.createConnection({ host, port });
    const timer = setTimeout(() => { socket.destroy(); reject(new Error('连接超时')); }, timeout);
    socket.once('connect', () => { clearTimeout(timer); socket.setTimeout(0); resolve(socket); });
    socket.once('error', error => { clearTimeout(timer); reject(error); });
  });
}

async function connectThrough(proxy: Upstream, targetHost: string, targetPort: number): Promise<net.Socket> {
  const socket = await connectTcp(proxy.host, proxy.port);
  return new Promise((resolve, reject) => {
    let buffer = Buffer.alloc(0);
    const timer = setTimeout(() => { socket.destroy(); reject(new Error('代理握手超时')); }, 6000);
    const cleanup = () => { clearTimeout(timer); socket.off('data', onData); socket.off('error', onError); };
    const onError = (error: Error) => { cleanup(); socket.destroy(); reject(error); };
    const onData = (chunk: Buffer) => {
      buffer = Buffer.concat([buffer, chunk]);
      const end = buffer.indexOf('\r\n\r\n');
      if (end < 0) {
        if (buffer.length > 65536) { cleanup(); socket.destroy(); reject(new Error('代理响应头过大')); }
        return;
      }
      const header = buffer.subarray(0, end).toString('latin1');
      cleanup();
      if (!/^HTTP\/\d(?:\.\d)?\s+200\b/i.test(header)) { socket.destroy(); reject(new Error('代理拒绝 CONNECT')); return; }
      const remaining = buffer.subarray(end + 4);
      if (remaining.length) socket.unshift(remaining);
      socket.setTimeout(0);
      resolve(socket);
    };
    socket.on('data', onData); socket.once('error', onError);
    const authority = `${targetHost.includes(':') ? `[${targetHost}]` : targetHost}:${targetPort}`;
    socket.write(`CONNECT ${authority} HTTP/1.1\r\nHost: ${authority}\r\nProxy-Connection: keep-alive\r\n\r\n`);
  });
}

export class FailoverRelay {
  private server: http.Server | null = null;
  private readonly samples: Record<string, HostSamples>;
  private persistTimer: NodeJS.Timeout | null = null;
  constructor(private readonly store: Store, private readonly port: number, private readonly adaptive: () => boolean = () => false) {
    this.samples = store.readJson<Record<string, HostSamples>>('route-performance.json', {});
  }
  private upstream(): Upstream | null {
    const state = this.store.readJson<{ mode: string; activeUrl?: string }>('proxy-failover.json', { mode: 'unknown' });
    if (state.mode !== 'proxy' || !state.activeUrl) return null;
    const normalized = normalizeProxyUrl(state.activeUrl);
    if (!normalized) return null;
    const url = new URL(normalized);
    return { host: url.hostname.replace(/^\[|\]$/g, ''), port: Number(url.port) };
  }
  private async connect(route: Route, upstream: Upstream | null, host: string, port: number): Promise<{ socket: net.Socket; latencyMs: number }> {
    if (route === 'PROXY' && !upstream) throw new Error('当前没有可用代理');
    const started = Date.now();
    const socket = route === 'DIRECT' ? await connectTcp(host, port) : await connectThrough(upstream!, host, port);
    return { socket, latencyMs: Date.now() - started };
  }
  private async race(upstream: Upstream, host: string, port: number): Promise<{ socket: net.Socket; route: Route; latencyMs: number }> {
    return new Promise((resolve, reject) => {
      let settled = false;
      let failures = 0;
      const pending = new Set<net.Socket>();
      const track = (promise: Promise<{ socket: net.Socket; latencyMs: number }>) => {
        void promise.then(result => pending.add(result.socket)).catch(() => {});
        return promise;
      };
      const direct = track(this.connect('DIRECT', null, host, port));
      const proxy = track(this.connect('PROXY', upstream, host, port));
      const start = (route: Route, promise: Promise<{ socket: net.Socket; latencyMs: number }>) => {
        void promise.then(result => {
          if (settled) { result.socket.destroy(); return; }
          settled = true;
          for (const socket of pending) if (socket !== result.socket) socket.destroy();
          resolve({ ...result, route });
        }).catch(() => {
          failures += 1;
          if (!settled && failures === 2) reject(new Error('直连与代理均无法连接目标'));
        });
      };
      start('DIRECT', direct); start('PROXY', proxy);
    });
  }
  private select(host: string): { explicit: Route | null; preferred: Route | null } {
    if (!this.adaptive()) return { explicit: 'PROXY', preferred: null };
    const explicit = explicitRouteForHost(host, loadRules(this.store.getConfig()));
    if (explicit) return { explicit, preferred: null };
    const samples = this.samples[host] ?? {};
    const timestamps = [samples.DIRECT?.updatedAt, samples.PROXY?.updatedAt].filter((value): value is string => Boolean(value)).map(value => Date.parse(value));
    if (timestamps.length === 2 && Date.now() - Math.min(...timestamps) > 5 * 60_000) {
      delete this.samples[host];
      return { explicit: null, preferred: null };
    }
    return { explicit: null, preferred: preferredRoute(samples) };
  }
  private record(host: string, route: Route, latencyMs: number, bytes: number, durationMs: number): void {
    if (!this.adaptive()) return;
    const previous = this.samples[host]?.[route];
    const bytesPerSecond = durationMs > 100 ? Math.round(bytes * 1000 / durationMs) : 0;
    this.samples[host] = {
      ...this.samples[host],
      [route]: {
        latencyMs: previous ? Math.round(previous.latencyMs * 0.7 + latencyMs * 0.3) : latencyMs,
        bytesPerSecond: previous?.bytesPerSecond && bytesPerSecond ? Math.round(previous.bytesPerSecond * 0.7 + bytesPerSecond * 0.3) : bytesPerSecond || previous?.bytesPerSecond || 0,
        samples: (previous?.samples ?? 0) + 1,
        updatedAt: new Date().toISOString(),
      },
    };
    const hosts = Object.keys(this.samples);
    if (hosts.length > 500) delete this.samples[hosts[0]];
    if (this.persistTimer) return;
    this.persistTimer = setTimeout(() => {
      this.persistTimer = null;
      this.store.writeJson('route-performance.json', this.samples);
    }, 1500);
    this.persistTimer.unref();
  }
  private async tunnel(client: net.Socket, head: Buffer, targetHost: string, targetPort: number): Promise<void> {
    let remote: net.Socket | null = null;
    try {
      const upstream = this.upstream();
      const { explicit, preferred } = this.select(targetHost);
      let connection: { socket: net.Socket; route: Route; latencyMs: number };
      if (explicit) {
        const result = await this.connect(explicit, upstream, targetHost, targetPort);
        connection = { ...result, route: explicit };
      } else if (preferred) {
        try {
          const result = await this.connect(preferred, upstream, targetHost, targetPort);
          connection = { ...result, route: preferred };
        } catch {
          const fallback = preferred === 'DIRECT' ? 'PROXY' : 'DIRECT';
          if (fallback === 'PROXY' && !upstream) throw new Error('目标连接失败');
          const result = await this.connect(fallback, upstream, targetHost, targetPort);
          connection = { ...result, route: fallback };
        }
      } else if (upstream) connection = await this.race(upstream, targetHost, targetPort);
      else {
        const result = await this.connect('DIRECT', null, targetHost, targetPort);
        connection = { ...result, route: 'DIRECT' };
      }
      remote = connection.socket;
      const started = Date.now();
      let bytes = 0;
      const count = (chunk: Buffer) => { bytes += chunk.length; };
      client.on('data', count); remote.on('data', count);
      let recorded = false;
      const finish = () => {
        if (recorded) return;
        recorded = true;
        this.record(targetHost, connection.route, connection.latencyMs, bytes, Date.now() - started);
      };
      const close = () => { client.destroy(); remote?.destroy(); finish(); };
      client.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      if (head.length) remote.write(head);
      client.pipe(remote); remote.pipe(client);
      client.setTimeout(0); remote.setTimeout(0);
      client.once('error', close); remote.once('error', close);
      client.once('close', finish); remote.once('close', finish);
    } catch { client.destroy(); remote?.destroy(); }
  }
  async start(): Promise<void> {
    if (this.server) return;
    this.server = http.createServer((request, response) => {
      if (request.url === '/health') { response.writeHead(200); response.end('ok'); return; }
      const upstream = this.upstream();
      const chunks: Buffer[] = [];
      request.on('data', chunk => chunks.push(Buffer.from(chunk)));
      request.on('end', () => {
        try {
          const target = new URL((request.url ?? '').replace(/^\/(?=https?:\/\/)/, ''));
          const { explicit, preferred } = this.select(target.hostname);
          const route = explicit ?? preferred ?? 'DIRECT';
          if (route === 'PROXY' && !upstream) { response.writeHead(502); response.end('Bad Gateway'); return; }
          const direct = route === 'DIRECT';
          const options: http.RequestOptions = direct ? {
            host: target.hostname, port: Number(target.port) || 80, method: request.method,
            path: `${target.pathname}${target.search}`, headers: { ...request.headers, host: target.host },
          } : { host: upstream!.host, port: upstream!.port, method: request.method, path: request.url, headers: request.headers };
          const outgoing = http.request(options, upstreamResponse => { response.writeHead(upstreamResponse.statusCode ?? 502, upstreamResponse.headers); upstreamResponse.pipe(response); });
          outgoing.on('error', () => {
            if (!response.headersSent) { response.writeHead(502); response.end('Bad Gateway'); } else response.destroy();
          });
          outgoing.end(Buffer.concat(chunks));
        } catch { response.writeHead(400); response.end('Bad Request'); }
      });
      request.on('error', () => response.destroy());
    });
    this.server.on('connect', (request, client, head) => {
      const authority = request.url ?? '';
      const match = authority.match(/^\[([^\]]+)\]:(\d+)$/) ?? authority.match(/^([^:]+):(\d+)$/);
      const host = match?.[1]; const port = match?.[2];
      if (!host || !Number(port)) { client.destroy(); return; }
      void this.tunnel(client as net.Socket, head, host, Number(port));
    });
    await new Promise<void>((resolve, reject) => {
      this.server!.once('error', reject);
      this.server!.listen(this.port, '127.0.0.1', () => resolve());
    });
  }
  async stop(): Promise<void> {
    if (this.persistTimer) clearTimeout(this.persistTimer);
    this.persistTimer = null;
    this.store.writeJson('route-performance.json', this.samples);
    if (!this.server) return;
    const server = this.server; this.server = null;
    server.closeAllConnections();
    await new Promise<void>(resolve => server.close(() => resolve()));
  }
}
