import { Store } from './store';
import { createPlatform } from './platform';
import { ConnectionGuardService } from './guard';
import { localNoProxy, proxyUrl } from './proxy';

function argument(name: string): string | undefined {
  const index = process.argv.indexOf(name);
  return index >= 0 ? process.argv[index + 1] : undefined;
}
const root = argument('--root');
if (!root) throw new Error('后台服务缺少 --root 数据目录');
if (argument('--resources')) process.env.AIGUARD_RESOURCE_DIR = argument('--resources');
const store = new Store(root);
const platform = createPlatform();
const guard = new ConnectionGuardService(store, platform);

async function cleanupLegacyEnv(): Promise<void> {
  const settings = await platform.getProxySettings().catch(() => null);
  if (!settings) return;
  const stale = ['HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy', 'ALL_PROXY', 'all_proxy']
    .some(name => (settings.env[name] ?? '').includes(':15239'));
  if (stale) {
    const proxy = proxyUrl(store.getConfig());
    await platform.setUserProxy(proxy, localNoProxy);
    store.log('env-cleanup', { proxy, reason: '旧版本地转发器端口 15239 已停用，环境变量改指 Clash 入口' });
  }
}

const heartbeatTimer = setInterval(() => {
  store.writeJson('background.json', { pid: process.pid, at: new Date().toISOString() });
}, 2000);
const guardTimer = setInterval(() => {
  void guard.tick().catch(error => store.log('guard-error', { error: error instanceof Error ? error.message : String(error) }));
}, 500);

void (async () => {
  store.writeJson('background.json', { pid: process.pid, at: new Date().toISOString() });
  await cleanupLegacyEnv();
})().catch(error => store.log('background-error', { error: error instanceof Error ? error.message : String(error) }));

const shutdown = () => {
  clearInterval(heartbeatTimer);
  clearInterval(guardTimer);
  process.exit(0);
};
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);
