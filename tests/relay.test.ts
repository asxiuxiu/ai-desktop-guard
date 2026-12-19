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
const port = 17339;

beforeEach(() => {
  root = fs.mkdtempSync(path.join(os.tmpdir(), 'aiguard-relay-'));
  store = new Store(root);
  relay = null; target = null;
});
afterEach(async () => {
  await relay?.stop();
  if (target) await new Promise<void>(resolve => target!.close(() => resolve()));
  fs.rmSync(root, { recursive: true, force: true });
});

describe('固定端口容错转发器', () => {
  it('上游不可用时普通 HTTP 请求逐连接回落直连', async () => {
    target = http.createServer((request, response) => { response.writeHead(200, { 'x-aiguard': 'ok' }); response.end(`path:${request.url}`); });
    await new Promise<void>(resolve => target!.listen(17340, '127.0.0.1', resolve));
    store.writeJson('proxy-failover.json', { mode: 'proxy', activeUrl: 'http://127.0.0.1:17398', failOpen: false });
    relay = new FailoverRelay(store, port); await relay.start();
    const response = await fetch(`http://127.0.0.1:${port}/health`);
    expect(await response.text()).toBe('ok');
    const proxied = await new Promise<string>((resolve, reject) => {
      const request = http.request({ host: '127.0.0.1', port, path: 'http://127.0.0.1:17340/demo?q=1', method: 'GET' }, response => {
        let body = ''; response.on('data', chunk => { body += chunk; }); response.on('end', () => resolve(body));
      });
      request.on('error', reject); request.end();
    });
    expect(proxied).toBe('path:/demo?q=1');
  });
  it('CONNECT 建立后转发首包且允许连接空闲', async () => {
    const echo = net.createServer(socket => socket.pipe(socket));
    await new Promise<void>(resolve => echo.listen(17341, '127.0.0.1', resolve));
    store.writeJson('proxy-failover.json', { mode: 'proxy', activeUrl: 'http://127.0.0.1:17398', failOpen: false });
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
});
