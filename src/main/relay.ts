import http from 'node:http';
import net from 'node:net';
import type { Store } from './store';
import { normalizeProxyUrl } from '../shared/utils';

interface Upstream { host: string; port: number }

function connectTcp(host: string, port: number, timeout = 8000): Promise<net.Socket> {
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
    const timer = setTimeout(() => { socket.destroy(); reject(new Error('代理握手超时')); }, 8000);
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
  constructor(private readonly store: Store, private readonly port: number) {}
  private upstream(): Upstream | null {
    const state = this.store.readJson<{ mode: string; activeUrl?: string }>('proxy-failover.json', { mode: 'unknown' });
    if (state.mode !== 'proxy' || !state.activeUrl) return null;
    const normalized = normalizeProxyUrl(state.activeUrl);
    if (!normalized) return null;
    const url = new URL(normalized);
    return { host: url.hostname.replace(/^\[|\]$/g, ''), port: Number(url.port) };
  }
  private async tunnel(client: net.Socket, head: Buffer, targetHost: string, targetPort: number): Promise<void> {
    let remote: net.Socket | null = null;
    try {
      const upstream = this.upstream();
      if (upstream) {
        try { remote = await connectThrough(upstream, targetHost, targetPort); }
        catch { remote = await connectTcp(targetHost, targetPort); }
      } else remote = await connectTcp(targetHost, targetPort);
      client.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      if (head.length) remote.write(head);
      client.pipe(remote); remote.pipe(client);
      client.setTimeout(0); remote.setTimeout(0);
      const close = () => { client.destroy(); remote?.destroy(); };
      client.once('error', close); remote.once('error', close);
    } catch { client.destroy(); remote?.destroy(); }
  }
  async start(): Promise<void> {
    if (this.server) return;
    this.server = http.createServer((request, response) => {
      if (request.url === '/health') { response.writeHead(200); response.end('ok'); return; }
      const upstream = this.upstream();
      const send = (useUpstream: Upstream | null, body: Buffer) => {
        let options: http.RequestOptions;
        try {
          if (useUpstream) options = { host: useUpstream.host, port: useUpstream.port, method: request.method, path: request.url, headers: request.headers };
          else {
            const target = new URL(request.url ?? '/');
            options = { hostname: target.hostname, port: target.port || 80, method: request.method, path: `${target.pathname}${target.search}`, headers: request.headers };
          }
        } catch { response.writeHead(400); response.end('Invalid proxy URL'); return; }
        const outgoing = http.request(options, upstreamResponse => { response.writeHead(upstreamResponse.statusCode ?? 502, upstreamResponse.headers); upstreamResponse.pipe(response); });
        outgoing.on('error', () => {
          if (useUpstream && !response.headersSent) { send(null, body); return; }
          if (!response.headersSent) { response.writeHead(502); response.end('Bad Gateway'); } else response.destroy();
        });
        outgoing.end(body);
      };
      const chunks: Buffer[] = [];
      request.on('data', chunk => chunks.push(Buffer.from(chunk)));
      request.on('end', () => send(upstream, Buffer.concat(chunks)));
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
    if (!this.server) return;
    const server = this.server; this.server = null;
    server.closeAllConnections();
    await new Promise<void>(resolve => server.close(() => resolve()));
  }
}
