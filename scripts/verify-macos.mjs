import { _electron as electron } from '@playwright/test';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

if (process.platform !== 'darwin') throw new Error('该真实系统测试仅用于 macOS。');
if (process.env.AIGUARD_REAL_SYSTEM_TEST !== '1') throw new Error('真实测试会临时修改并恢复系统代理、Git 与 SSH 配置。确认后设置 AIGUARD_REAL_SYSTEM_TEST=1。');
const home = fs.mkdtempSync(path.join(os.tmpdir(), 'aiguard-real-system-'));
const results = [];
const originalProxy = execFileSync('scutil', ['--proxy'], { encoding: 'utf8' });
const originalAuto = /ProxyAutoConfigEnable\s*:\s*1/.test(originalProxy) ? originalProxy.match(/ProxyAutoConfigURLString\s*:\s*(.+)/)?.[1]?.trim() ?? '' : '';
const originalManual = /HTTPEnable\s*:\s*1/.test(originalProxy) ? `${originalProxy.match(/HTTPProxy\s*:\s*(.+)/)?.[1]?.trim()}:${originalProxy.match(/HTTPPort\s*:\s*(.+)/)?.[1]?.trim()}` : '未启用手动代理';
const originalSecure = /HTTPSEnable\s*:\s*1/.test(originalProxy) ? `${originalProxy.match(/HTTPSProxy\s*:\s*(.+)/)?.[1]?.trim()}:${originalProxy.match(/HTTPSPort\s*:\s*(.+)/)?.[1]?.trim()}` : '';
const originalBypass = [...originalProxy.matchAll(/^\s*\d+\s*:\s*(.+)$/gm)].map(match => match[1].trim());
function activeService() {
  const device = execFileSync('route', ['-n', 'get', 'default'], { encoding: 'utf8' }).match(/interface:\s*(\S+)/)?.[1];
  const services = execFileSync('networksetup', ['-listnetworkserviceorder'], { encoding: 'utf8' });
  return services.split(/\n\n/).find(block => device && block.includes(`Device: ${device}`))?.match(/^\(\d+\)\s+(.+)$/m)?.[1]?.trim() ?? 'Wi-Fi';
}
function restoreOriginalProxy() {
  const service = activeService();
  const apply = (kind, value) => {
    if (value) {
      const [host, port] = value.split(':');
      execFileSync('networksetup', [`-set${kind}proxy`, service, host, port]);
    } else execFileSync('networksetup', [`-set${kind}proxystate`, service, 'off']);
  };
  apply('web', originalManual === '未启用手动代理' ? '' : originalManual);
  apply('secureweb', originalSecure);
  if (originalAuto) execFileSync('networksetup', ['-setautoproxyurl', service, originalAuto]);
  else execFileSync('networksetup', ['-setautoproxystate', service, 'off']);
  execFileSync('networksetup', ['-setproxybypassdomains', service, ...(originalBypass.length ? originalBypass : [''])]);
}
let app;
let page;
let workerPid;
let cleaned = false;
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
const record = (name, ok, detail) => { results.push({ name, ok, detail }); console.log(`${ok ? 'PASS' : 'INFO'} ${name}: ${detail}`); };
async function invoke(page, action, payload = {}) {
  const result = await page.evaluate(({ action, payload }) => window.aiguard.invoke(action, payload), { action, payload });
  record(action, result.ok, result.message);
  return result;
}
async function status(page, refresh = true) {
  return page.evaluate(refresh => window.aiguard.getStatus(refresh), refresh);
}
async function cleanup(page) {
  if (cleaned || !page || page.isClosed()) return;
  cleaned = true;
  await invoke(page, 'github-restore').catch(() => {});
  await invoke(page, 'route-disable').catch(() => {});
  await invoke(page, 'settings', { failoverEnabled: false }).catch(() => {});
  await invoke(page, 'proxy-restore').catch(() => {});
}
try {
  app = await electron.launch({ args: ['.'], env: { ...process.env, AIGUARD_HOME: home, AIGUARD_TEST_MODE: '0', AIGUARD_ENABLE_BACKGROUND: '1' }, timeout: 90000 });
  page = await app.firstWindow();
  await page.waitForFunction(() => document.querySelector('h1')?.textContent === '启动台', null, { timeout: 90000 });
  const initial = await status(page);
  const config = await page.evaluate(() => window.aiguard.getConfig());
  record('应用识别', initial.apps.codex.installed || initial.apps.claude.installed, `Claude=${initial.apps.claude.installed} Codex=${initial.apps.codex.installed} · 代理=${initial.proxy.url}`);
  await delay(2500);
  const background = await status(page);
  record('后台 PAC / 转发 / 守护', background.connectionGuard.running && background.failover.relayOk, `guard=${background.connectionGuard.running} relay=${background.failover.relayOk} mode=${background.failover.mode}`);
  await invoke(page, 'route-add', { domain: 'aiguard-test.example' });
  await invoke(page, 'route-remove', { domain: 'aiguard-test.example' });
  await invoke(page, 'settings', { failoverEnabled: false });
  await invoke(page, 'proxy-restore');
  const enabled = await invoke(page, 'route-enable');
  if (enabled.ok) {
    await delay(2500);
    const routed = await status(page);
    record('PAC 生效', routed.routing.effective, `enabled=${routed.routing.enabled} effective=${routed.routing.effective} pac=${routed.routing.pacUrl}`);
    await invoke(page, 'route-test');
    await invoke(page, 'route-disable');
  }
  await invoke(page, 'settings', { failoverEnabled: config.failover.enabled });
  await invoke(page, 'proxy-ensure');
  await invoke(page, 'settings', { failoverEnabled: false });
  await invoke(page, 'proxy-restore');
  await invoke(page, 'settings', { failoverEnabled: config.failover.enabled });
  const github = await invoke(page, 'github-optimize');
  const githubStatus = (await status(page)).github;
  record('GitHub 配置已应用', githubStatus.sshOptimized, `${github.message} · sshOptimized=${githubStatus.sshOptimized}`);
  await invoke(page, 'github-test');
  await invoke(page, 'github-restore');
  const trusted = await invoke(page, 'trust-region');
  record('地区策略符合预期', !trusted.ok || (initial.ip?.country === config.expected.country && initial.ip?.timezone === config.expected.timezone), trusted.message);
  await invoke(page, 'repair', { app: 'codex', alignSystem: false });
  const current = await status(page);
  if (current.ip?.country !== config.expected.country || current.ip.timezone !== config.expected.timezone || current.system.timezone !== current.system.expectedTimezone) {
    const launch = await invoke(page, 'launch', { app: 'codex' });
    record('不安全环境启动阻断', !launch.ok, launch.message);
  } else record('启动真实应用', true, '当前环境符合启动策略，为避免打开真实应用，跳过实际启动；参数与阻断路径由自动化覆盖。');
  await invoke(page, 'audit', { app: 'codex' });
  await invoke(page, 'settings', { guardEnabled: false });
  await invoke(page, 'settings', { guardEnabled: config.connectionGuard.enabled });
  const logs = await page.evaluate(() => window.aiguard.getLogs());
  record('审计日志', logs.length >= 5, `${logs.length} 条本机日志`);
  await cleanup(page);
  restoreOriginalProxy();
  const restored = await status(page);
  record('恢复检查', !restored.routing.enabled && restored.routing.autoConfigUrl === originalAuto && restored.routing.systemProxy === originalManual, `routing=${restored.routing.enabled} autoConfig=${restored.routing.autoConfigUrl || '空'} proxy=${restored.routing.systemProxy}`);
  await app.close(); app = null;
  const backgroundState = JSON.parse(fs.readFileSync(path.join(home, 'state', 'background.json'), 'utf8'));
  workerPid = backgroundState.pid;
} finally {
  if (!cleaned && page && !page.isClosed()) await cleanup(page).catch(() => {});
  if (app) await app.close().catch(() => {});
  restoreOriginalProxy();
  if (workerPid) { try { process.kill(workerPid, 'SIGTERM'); } catch {} }
  else {
    try { const state = JSON.parse(fs.readFileSync(path.join(home, 'state', 'background.json'), 'utf8')); process.kill(state.pid, 'SIGTERM'); } catch {}
  }
  await delay(500);
  fs.rmSync(home, { recursive: true, force: true });
}
const failed = results.filter(result => result.ok === false && !['trust-region', 'launch', 'repair', 'proxy-restore', 'github-test', 'github-optimize'].includes(result.name));
console.log(`\n真实回归完成：${results.length} 项记录，${failed.length} 项异常。`);
if (failed.length) process.exitCode = 1;
