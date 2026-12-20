import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import net from 'node:net';
import { Store } from '../src/main/store';
import { FailoverRelay } from '../src/main/relay';

let root: string;
let store: Store;
let relay: FailoverRelay | null;
let target: http.Server | null;
let upstream: net.Server | null;
const port = 17339;

beforeEach(() => {
  root = fs.mkdtempSync(path.join(os.tmpdir(), 'aiguard-relay-'));
  store = new Store(root);
  relay = null; target = null; upstream = null;
});
afterEach(async () => {
  await relay?.stop();
  if (upstream) await new Promise<void>(resolve => upstream!.close(() => resolve()));
  if (target) await new Promise<void>(resolve => target!.close(() => resolve()));
  fs.rmSync(root, { recursive: true, force: true });
});

describe('固定端口容错转发器', () => {
  it('上游不可用时普通 HTTP 请求返回 502 且不直连目标', async () => {
    let directHits = 0;
    target = http.createServer((request, response) => { directHits += 1; response.writeHead(200); response.end(`path:${request.url}`); });
    await new Promise<void>(resolve => target!.listen(17340, '127.0.0.1', resolve));
    store.writeJson('proxy-failover.json', { mode: 'proxy', activeUrl: 'http://127.0.0.1:17398', failOpen: false });
    relay = new FailoverRelay(store, port); await relay.start();
    const health = await fetch(`http://127.0.0.1:${port}/health`);
    expect(await health.text()).toBe('ok');
    const response = await fetch(`http://127.0.0.1:${port}/http://127.0.0.1:17340/demo?q=1`);
    expect(response.status).toBe(502);
    expect(directHits).toBe(0);
  });
  it('CONNECT 建立后转发首包且允许连接空闲', async () => {
    const echo = net.createServer(socket => socket.pipe(socket));
    await new Promise<void>(resolve => echo.listen(17341, '127.0.0.1', resolve));
    upstream = net.createServer(client => {
      let buffer = Buffer.alloc(0);
      const onData = (chunk: Buffer) => {
        buffer = Buffer.concat([buffer, chunk]);
        const end = buffer.indexOf('\r\n\r\n');
        if (end < 0) return;
        client.off('data', onData);
        const authority = buffer.subarray(0, end).toString().match(/^CONNECT ([^:]+):(\d+)/);
        if (!authority) { client.destroy(); return; }
        const remote = net.createConnection({ host: authority[1], port: Number(authority[2]) });
        remote.once('connect', () => {
          client.write('HTTP/1.1 200 Connection Established\r\n\r\n');
          const head = buffer.subarray(end + 4);
          if (head.length) remote.write(head);
          client.pipe(remote); remote.pipe(client);
        });
      };
      client.on('data', onData);
    });
    await new Promise<void>(resolve => upstream!.listen(17342, '127.0.0.1', resolve));
    store.writeJson('proxy-failover.json', { mode: 'proxy', activeUrl: 'http://127.0.0.1:17342', failOpen: false });
    relay = new FailoverRelay(store, port); await relay.start();
    const socket = net.createConnection({ host: '127.0.0.1', port });
    await new Promise<void>(resolve => socket.once('connect', resolve));
    socket.write('CONNECT 127.0.0.1:17341 HTTP/1.1\r\nHost: 127.0.0.1:17341\r\n\r\nfirst-packet');
    let received = Buffer.alloc(0);
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('CONNECT 响应超时')), 3000);
      socket.on('data', chunk => {
        received = Buffer.concat([received, chunk]);
        if (received.includes('first-packet')) { clearTimeout(timer); resolve(); }
      });
    });
    expect(received.toString()).toContain('200 Connection Established');
    await new Promise(resolve => setTimeout(resolve, 1100));
    expect(socket.destroyed).toBe(false);
    socket.destroy();
    await new Promise<void>(resolve => echo.close(() => resolve()));
  });
  it('上游不可用时 CONNECT 断开且不直连目标', async () => {
    let directConnections = 0;
    target = http.createServer();
    target.on('connection', () => { directConnections += 1; });
    await new Promise<void>(resolve => target!.listen(17340, '127.0.0.1', resolve));
    store.writeJson('proxy-failover.json', { mode: 'proxy', activeUrl: 'http://127.0.0.1:17398', failOpen: false });
    relay = new FailoverRelay(store, port); await relay.start();
    const socket = net.createConnection({ host: '127.0.0.1', port });
    await new Promise<void>(resolve => socket.once('connect', resolve));
    socket.write('CONNECT 127.0.0.1:17340 HTTP/1.1\r\nHost: 127.0.0.1:17340\r\n\r\n');
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('CONNECT 未被及时拒绝')), 3000);
      socket.once('close', () => { clearTimeout(timer); resolve(); });
      socket.once('error', () => { /* 连接拒绝由 close 事件完成断言。 */ });
    });
    expect(directConnections).toBe(0);
  });
});
