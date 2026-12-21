import { app, BrowserWindow, Tray, Menu, nativeImage, ipcMain, shell } from 'electron';
import path from 'node:path';
import fs from 'node:fs';
import { spawn } from 'node:child_process';
import { Store } from './store';
import { createPlatform } from './platform';
import { GuardService } from './service';
import { UpdateService } from './updates';
import type { GuardState } from '../shared/types';

const testMode = process.env.AIGUARD_TEST_MODE === '1';
if (process.env.AIGUARD_HOME) app.setPath('userData', path.join(process.env.AIGUARD_HOME, 'electron'));
const gotLock = app.requestSingleInstanceLock();
if (!gotLock) app.quit();
let mainWindow: BrowserWindow | null = null;
let tray: Tray | null = null;
let quitting = false;
let store: Store;
let service: GuardService;
let updates: UpdateService;

function migrateLegacy(store: Store): void {
  if (process.env.AIGUARD_HOME || app.isPackaged) return;
  const legacyConfig = path.join(process.cwd(), 'config.json');
  if (!fs.existsSync(store.configPath) && fs.existsSync(legacyConfig)) fs.copyFileSync(legacyConfig, store.configPath);
  const legacyState = path.join(process.cwd(), 'state', 'state.json');
  if (!fs.existsSync(store.statePath) && fs.existsSync(legacyState)) {
    const legacy = store.readJson<{ trustedIps?: GuardState['trustedIps']; lastVersions?: GuardState['lastVersions'] } | null>(legacyState, null);
    if (legacy) { const state = store.getState(); state.trustedIps = legacy.trustedIps ?? {}; state.lastVersions = legacy.lastVersions ?? {}; store.saveState(state); }
  }
}
function showWindow(): void {
  if (!mainWindow) return;
  if (mainWindow.isMinimized()) mainWindow.restore();
  mainWindow.show(); mainWindow.focus();
}
function ensureBackground(): void {
  if (testMode || !store || (!app.isPackaged && process.env.AIGUARD_ENABLE_BACKGROUND !== '1')) return;
  const state = store.readJson<{ pid?: number }>('background.json', {});
  if (state.pid) {
    try { process.kill(state.pid, 0); return; } catch { /* 启动新的后台进程。 */ }
  }
  const child = spawn(process.execPath, [path.join(__dirname, 'background.cjs'), '--root', store.root, '--resources', process.env.AIGUARD_RESOURCE_DIR ?? process.cwd()], {
    detached: true, stdio: 'ignore', windowsHide: true,
    env: { ...process.env, ELECTRON_RUN_AS_NODE: '1' },
  });
  child.unref();
  store.writeJson('background.json', { pid: child.pid, at: new Date().toISOString() });
}
function createWindow(): void {
  mainWindow = new BrowserWindow({
    width: 1240, height: 820, minWidth: 760, minHeight: 600,
    show: false, title: 'AI 环境守卫', backgroundColor: '#262727',
    titleBarStyle: process.platform === 'darwin' ? 'hiddenInset' : 'hidden',
    titleBarOverlay: process.platform === 'win32' ? { color: '#262727', symbolColor: '#cbcbc9', height: 38 } : false,
    icon: path.join(process.env.AIGUARD_RESOURCE_DIR ?? process.cwd(), 'assets', 'icon.png'),
    webPreferences: { preload: path.join(__dirname, 'preload.cjs'), contextIsolation: true, nodeIntegration: false, sandbox: true },
  });
  mainWindow.once('ready-to-show', () => mainWindow?.show());
  mainWindow.on('close', event => {
    if (!quitting && store.getPreferences().closeToTray) { event.preventDefault(); mainWindow?.hide(); }
  });
  mainWindow.on('closed', () => { mainWindow = null; });
  if (process.env.VITE_DEV_SERVER_URL) void mainWindow.loadURL(process.env.VITE_DEV_SERVER_URL);
  else void mainWindow.loadFile(path.join(__dirname, '..', 'renderer', 'index.html'));
}
function createTray(): void {
  const file = path.join(process.env.AIGUARD_RESOURCE_DIR ?? process.cwd(), 'assets', 'icon.png');
  let image = nativeImage.createFromPath(file);
  if (image.isEmpty()) image = nativeImage.createEmpty();
  tray = new Tray(process.platform === 'darwin' ? image.resize({ width: 18, height: 18 }) : image);
  if (process.platform === 'darwin') { const template = image.resize({ width: 18, height: 18 }); template.setTemplateImage(true); tray.setImage(template); }
  tray.setToolTip('AI 环境守卫');
  tray.setContextMenu(Menu.buildFromTemplate([
    { label: '打开 AI 环境守卫', click: showWindow },
    { label: '立即巡检代理', click: () => { void service.invoke('proxy-ensure'); } },
    { type: 'separator' },
    { label: '退出界面', click: () => { quitting = true; app.quit(); } },
  ]));
  tray.on('click', showWindow);
}

app.on('second-instance', showWindow);
app.whenReady().then(() => {
  if (!gotLock) return;
  if (app.isPackaged) process.env.AIGUARD_RESOURCE_DIR = process.resourcesPath;
  store = new Store(process.env.AIGUARD_HOME ?? app.getPath('userData'));
  migrateLegacy(store);
  service = new GuardService(store, createPlatform(), testMode);
  updates = new UpdateService(app.getVersion(), process.platform === 'darwin' ? 'darwin' : 'win32', process.arch, store.root, testMode, progress => mainWindow?.webContents.send('update-progress', progress), () => service.routing.activeProxy(store.getConfig()));
  service.onBackground = ensureBackground;
  if (app.isPackaged && !testMode) app.setLoginItemSettings({ openAtLogin: true, openAsHidden: true });
  ensureBackground(); createTray(); createWindow();
  if (!testMode) setTimeout(() => { void updates.check().then(info => { if (info.available) mainWindow?.webContents.send('update-available', info); }).catch(() => {}); }, 8000);
  app.on('activate', () => { if (!mainWindow) createWindow(); else showWindow(); });
});
app.on('before-quit', () => { quitting = true; });
app.on('window-all-closed', () => { if (process.platform !== 'darwin') { /* 托盘继续运行。 */ } });

ipcMain.handle('app:download', (_event, appKey: string) => {
  const urls: Record<string, string> = { claude: 'https://claude.ai/download', codex: 'https://openai.com/chatgpt/download/' };
  const url = urls[appKey];
  if (!url) throw new Error('未知应用。');
  return shell.openExternal(url);
});
ipcMain.handle('updates:check', () => updates.check());
ipcMain.handle('updates:download', (_event, assetName: string) => updates.download(assetName));
ipcMain.handle('updates:open', async (_event, fileName: string) => {
  if (fileName !== path.basename(fileName) || !/\.(dmg|exe)$/i.test(fileName)) throw new Error('更新文件路径无效。');
  const target = path.join(store.root, 'updates', fileName);
  if (!fs.existsSync(target)) throw new Error('更新文件不存在，请重新下载。');
  const error = await shell.openPath(target);
  if (error) throw new Error(error);
});
ipcMain.handle('updates:release', () => shell.openExternal('https://github.com/asxiuxiu/ai-desktop-guard/releases/latest'));
ipcMain.handle('status', (_event, refresh: boolean) => service.status(refresh));
ipcMain.handle('config', () => service.store.getConfig());
ipcMain.handle('preferences:get', () => service.store.getPreferences());
ipcMain.handle('preferences:set', (_event, value) => service.store.setPreferences(value));
ipcMain.handle('logs', () => service.store.getLogs());
ipcMain.handle('invoke', (_event, action: string, payload: Record<string, unknown>) => service.invoke(action, payload));
ipcMain.handle('open', async (_event, kind: 'config' | 'data' | 'logs') => {
  const target = kind === 'config' ? service.store.configPath : kind === 'logs' ? service.store.logsDir : service.store.root;
  await shell.openPath(target);
});
