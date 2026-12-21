import { Store } from './store';
import { createPlatform } from './platform';
import { PacServer, RoutingService } from './routing';
import { GithubService } from './github';
import { FailoverRelay } from './relay';
import { FailoverService } from './failover';
import { ConnectionGuardService } from './guard';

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
const routing = new RoutingService(store, platform);
const github = new GithubService(store, () => routing.activeProxy(store.getConfig()));
const failover = new FailoverService(store, platform, async url => {
  const backup = store.readJson<{ active?: boolean }>('github-backup.json', {});
  if (backup.active && url) await github.optimize();
  else if (backup.active) await github.restore();
});
let pac: PacServer | null = null;
let relay: FailoverRelay | null = null;
let relayPort = 0;
let pacPort = 0;
let ensuring = false;

async function reconcile(): Promise<void> {
  const config = store.getConfig();
  const routing = store.readJson<{ active?: boolean }>('routing-backup.json', {});
  const proxyState = store.readJson<{ mode?: string }>('proxy-failover.json', {});
  if (routing.active && proxyState.mode !== 'direct' && pacPort !== config.routing.pacPort) {
    await pac?.stop(); pac = new PacServer(store, config.routing.pacPort); await pac.start(); pacPort = config.routing.pacPort;
  } else if ((!routing.active || proxyState.mode === 'direct') && pac) {
    await pac.stop(); pac = null; pacPort = 0;
  }
  if ((config.failover.enabled || routing.active) && relayPort !== config.failover.localProxyPort) {
    await relay?.stop(); relay = new FailoverRelay(store, config.failover.localProxyPort, () => store.readJson<{ active?: boolean }>('routing-backup.json', {}).active === true); await relay.start(); relayPort = config.failover.localProxyPort;
  } else if (!config.failover.enabled && !routing.active && relay) {
    await relay.stop(); relay = null; relayPort = 0;
  }
  store.writeJson('background.json', { pid: process.pid, at: new Date().toISOString(), pacPort, relayPort });
}

const reconcileTimer = setInterval(() => { void reconcile().catch(error => store.log('background-error', { error: error instanceof Error ? error.message : String(error) })); }, 2000);
const guardTimer = setInterval(() => { void guard.tick().catch(error => store.log('guard-error', { error: error instanceof Error ? error.message : String(error) })); }, 500);
const failoverTimer = setInterval(async () => {
  if (ensuring) return;
  const config = store.getConfig();
  const lastProbe = store.readJson<{ lastProbeAt?: string }>('proxy-failover.json', {}).lastProbeAt;
  if (!config.failover.enabled || (lastProbe && Date.now() - Date.parse(lastProbe) < config.failover.watchIntervalMinutes * 60000)) return;
  ensuring = true;
  try { await failover.ensure('scheduled'); await reconcile(); }
  catch (error) { store.log('proxy-failover-error', { error: error instanceof Error ? error.message : String(error) }); }
  finally { ensuring = false; }
}, 30000);
async function bootstrap(): Promise<void> {
  await reconcile();
  if (store.getConfig().failover.enabled) {
    try { await failover.ensure('background-start'); await reconcile(); }
    catch (error) { store.log('proxy-failover-error', { error: error instanceof Error ? error.message : String(error) }); }
  }
}
void bootstrap().catch(error => store.log('background-error', { error: error instanceof Error ? error.message : String(error) }));
const shutdown = async () => {
  clearInterval(reconcileTimer); clearInterval(guardTimer); clearInterval(failoverTimer);
  await pac?.stop(); await relay?.stop(); process.exit(0);
};
process.on('SIGTERM', () => { void shutdown(); });
process.on('SIGINT', () => { void shutdown(); });
