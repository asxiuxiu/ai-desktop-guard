import { contextBridge, ipcRenderer } from 'electron';
import type { GuardBridge } from '../shared/types';

const bridge: GuardBridge = {
  platform: process.platform === 'darwin' ? 'darwin' : 'win32',
  getStatus: (refresh = false) => ipcRenderer.invoke('status', refresh),
  getConfig: () => ipcRenderer.invoke('config'),
  getPreferences: () => ipcRenderer.invoke('preferences:get'),
  setPreferences: value => ipcRenderer.invoke('preferences:set', value),
  getLogs: () => ipcRenderer.invoke('logs'),
  invoke: (action, payload) => ipcRenderer.invoke('invoke', action, payload),
  openPath: kind => ipcRenderer.invoke('open', kind),
  checkForUpdates: () => ipcRenderer.invoke('updates:check'),
  downloadUpdate: assetName => ipcRenderer.invoke('updates:download', assetName),
  openUpdate: fileName => ipcRenderer.invoke('updates:open', fileName),
  openAppDownload: app => ipcRenderer.invoke('app:download', app),
  openReleasePage: () => ipcRenderer.invoke('updates:release'),
  onUpdateAvailable: callback => {
    const listener = (_event: Electron.IpcRendererEvent, info: Parameters<typeof callback>[0]) => callback(info);
    ipcRenderer.on('update-available', listener);
    return () => { ipcRenderer.removeListener('update-available', listener); };
  },
  onUpdateProgress: callback => {
    const listener = (_event: Electron.IpcRendererEvent, progress: Parameters<typeof callback>[0]) => callback(progress);
    ipcRenderer.on('update-progress', listener);
    return () => { ipcRenderer.removeListener('update-progress', listener); };
  },
};
contextBridge.exposeInMainWorld('aiguard', bridge);
