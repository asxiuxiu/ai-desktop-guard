import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { once } from 'node:events';
import { spawn } from 'node:child_process';
import { finished } from 'node:stream/promises';
import type { UpdateAssetInfo, UpdateCheckResult, UpdateDownloadResult, UpdateProgress } from '../shared/types';
import { normalizeProxyUrl } from '../shared/utils';
import { curlBinary } from './process';

export type DownloadRoute = 'DIRECT' | 'PROXY';
interface RouteSpeed { route: DownloadRoute; bytesPerSecond: number }
interface DownloadPart { index: number; start: number; end: number; file: string }

export function createDownloadParts(size: number, directory: string, count = 8): DownloadPart[] {
  const chunk = Math.ceil(size / count);
  return Array.from({ length: count }, (_, index) => {
    const start = index * chunk;
    return { index, start, end: Math.min(size - 1, (index + 1) * chunk - 1), file: path.join(directory, `part-${index}`) };
  }).filter(part => part.start < size);
}
export function fastestRoute(speeds: RouteSpeed[]): DownloadRoute {
  return speeds.reduce((best, item) => item.bytesPerSecond > best.bytesPerSecond ? item : best).route;
}

interface GithubAsset { name: string; size: number; browser_download_url: string }
interface GithubRelease { tag_name: string; name: string; body: string; published_at: string; assets: GithubAsset[] }

export function compareVersions(left: string, right: string): number {
  const parse = (value: string) => {
    const [core, prerelease] = value.replace(/^v/i, '').split('-', 2);
    return { parts: core.split('.').map(part => Number(part) || 0), prerelease: prerelease ?? '' };
  };
  const a = parse(left); const b = parse(right);
  for (let index = 0; index < Math.max(a.parts.length, b.parts.length); index++) {
    const difference = (a.parts[index] ?? 0) - (b.parts[index] ?? 0);
    if (difference) return Math.sign(difference);
  }
  if (a.prerelease === b.prerelease) return 0;
  if (!a.prerelease) return 1;
  if (!b.prerelease) return -1;
  return a.prerelease.localeCompare(b.prerelease, 'en', { numeric: true });
}

export function metadataEntries(text: string): Array<{ name: string; sha512: string; size: number }> {
  const entries: Array<{ name: string; sha512: string; size: number }> = [];
  const lines = text.split(/\r?\n/);
  for (let index = 0; index < lines.length; index++) {
    const match = lines[index].match(/^\s*-\s+url:\s*(.+?)\s*$/);
    if (!match) continue;
    const name = match[1].replace(/^['"]|['"]$/g, '');
    let sha512 = ''; let size = 0;
    for (let offset = 1; offset <= 4 && index + offset < lines.length; offset++) {
      const line = lines[index + offset];
      if (/^\s*-\s+url:/.test(line)) break;
      sha512 = line.match(/^\s*sha512:\s*(.+?)\s*$/)?.[1] ?? sha512;
      size = Number(line.match(/^\s*size:\s*(\d+)\s*$/)?.[1] ?? size) || size;
    }
    entries.push({ name, sha512, size });
  }
  return entries;
}

async function fetchGithub(url: string, timeout = 20000): Promise<Response> {
  const response = await fetch(url, { headers: { Accept: 'application/vnd.github+json', 'User-Agent': 'AI-Desktop-Guard-Updater', 'X-GitHub-Api-Version': '2022-11-28' }, signal: AbortSignal.timeout(timeout) });
  if (!response.ok) throw new Error(response.status === 403 ? 'GitHub 请求受到限流，请稍后重试或打开 Release 页面。' : `GitHub 返回 HTTP ${response.status}`);
  return response;
}

export class UpdateService {
  private latest: UpdateCheckResult | null = null;
  private releaseUrl = 'https://github.com/asxiuxiu/ai-desktop-guard/releases/latest';
  constructor(private readonly currentVersion: string, private readonly platform: 'darwin' | 'win32', private readonly arch: string, private readonly root: string, private readonly testMode = false, private readonly onProgress: (progress: UpdateProgress) => void = () => {}, private readonly proxyUrl: () => string | null = () => null) {}
  private expectedNames(version: string): string[] {
    const extension = this.platform === 'darwin' ? 'dmg' : 'exe';
    return [`ai-desktop-guard-${version}-${this.platform === 'darwin' ? 'mac' : 'win'}-${this.arch}.${extension}`];
  }
  async check(): Promise<UpdateCheckResult> {
    if (this.testMode) {
      this.latest = { currentVersion: this.currentVersion, latestVersion: this.currentVersion, available: false, tagName: `v${this.currentVersion}`, publishedAt: new Date().toISOString(), notes: '测试环境已是最新版本。', asset: null };
      return this.latest;
    }
    const response = await fetchGithub('https://api.github.com/repos/asxiuxiu/ai-desktop-guard/releases/latest');
    const release = await response.json() as GithubRelease;
    const latestVersion = release.tag_name.replace(/^v/i, '');
    const metadataName = this.platform === 'darwin' ? 'latest-mac.yml' : 'latest.yml';
    const metadataAsset = release.assets.find(asset => asset.name === metadataName);
    if (!metadataAsset) throw new Error('最新 Release 缺少更新元数据，请打开 Release 页面手动下载。');
    const metadata = metadataEntries(await (await fetchGithub(metadataAsset.browser_download_url)).text());
    const expectedNames = this.expectedNames(latestVersion);
    const entry = metadata.find(item => expectedNames.includes(item.name));
    const asset = release.assets.find(item => expectedNames.includes(item.name));
    if (!entry?.sha512 || !asset) throw new Error(`最新 Release 缺少 ${this.platform === 'darwin' ? `macOS ${this.arch}` : 'Windows x64'} 安装包或 SHA-512 校验信息。`);
    const updateAsset: UpdateAssetInfo = { name: asset.name, size: asset.size || entry.size, sha512: entry.sha512, downloadUrl: asset.browser_download_url };
    this.latest = {
      currentVersion: this.currentVersion, latestVersion, available: compareVersions(latestVersion, this.currentVersion) > 0,
      tagName: release.tag_name, publishedAt: release.published_at, notes: release.body || '本次发布未填写更新说明。', asset: updateAsset,
    };
    return this.latest;
  }
  private async validFile(file: string, asset: UpdateAssetInfo): Promise<boolean> {
    try {
      const stat = fs.statSync(file);
      if (stat.size !== asset.size) return false;
      const hash = crypto.createHash('sha512');
      for await (const chunk of fs.createReadStream(file)) hash.update(chunk as Buffer);
      return hash.digest('base64') === asset.sha512;
    } catch { return false; }
  }
  private routeArguments(route: DownloadRoute, proxy: string | null): string[] {
    return route === 'PROXY' ? ['--proxy', proxy!] : ['--noproxy', '*'];
  }
  private async probe(url: string, route: DownloadRoute, proxy: string | null, directory: string): Promise<RouteSpeed | null> {
    const file = path.join(directory, `probe-${route.toLowerCase()}-${process.pid}`);
    const started = Date.now();
    try {
      const size = 2 * 1024 * 1024;
      const args = ['-fLsS', '--connect-timeout', '6', '--max-time', '18', '--max-filesize', String(size), '--range', `0-${size - 1}`, ...this.routeArguments(route, proxy), '-o', file, url];
      const code = await new Promise<number>((resolve, reject) => {
        const child = spawn(curlBinary, args, { windowsHide: true, stdio: 'ignore' });
        child.once('error', reject); child.once('exit', value => resolve(value ?? 1));
      });
      const bytes = fs.statSync(file).size;
      if (code !== 0 || bytes === 0) return null;
      return { route, bytesPerSecond: Math.round(bytes * 1000 / Math.max(1, Date.now() - started)) };
    } catch { return null; }
    finally { try { fs.unlinkSync(file); } catch { /* 测速文件可能尚未创建。 */ } }
  }
  private async downloadPart(url: string, route: DownloadRoute, proxy: string | null, part: DownloadPart): Promise<void> {
    const expected = part.end - part.start + 1;
    let lastError = '';
    for (let attempt = 0; attempt < 4; attempt++) {
      const current = fs.existsSync(part.file) ? fs.statSync(part.file).size : 0;
      if (current === expected) return;
      if (current > expected) { fs.unlinkSync(part.file); continue; }
      const start = part.start + current;
      const args = ['-fLsS', '--connect-timeout', '10', '--max-time', '300', '--range', `${start}-${part.end}`, ...this.routeArguments(route, proxy), url];
      const output = fs.createWriteStream(part.file, { flags: current ? 'a' : 'w' });
      const child = spawn(curlBinary, args, { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
      let stderr = '';
      child.stderr.on('data', chunk => { if (stderr.length < 4000) stderr += chunk.toString(); });
      child.stdout.pipe(output);
      try {
        const code = await new Promise<number>((resolve, reject) => {
          child.once('error', reject); child.once('exit', value => resolve(value ?? 1));
        });
        await finished(output);
        const size = fs.statSync(part.file).size;
        if (code === 0 && size === expected) return;
        if (size > expected) throw new Error(`分段 ${part.index + 1} 超过预期大小，服务器可能不支持 Range。`);
        lastError = stderr.trim() || `curl 退出码 ${code}，分段已下载 ${size}/${expected} 字节`;
      } catch (error) {
        output.destroy();
        lastError = error instanceof Error ? error.message : String(error);
      }
    }
    throw new Error(`安装包分段 ${part.index + 1} 下载失败：${lastError}`);
  }
  private reportParts(asset: UpdateAssetInfo, parts: DownloadPart[]): void {
    const downloaded = parts.reduce((sum, part) => {
      try { return sum + Math.min(fs.statSync(part.file).size, part.end - part.start + 1); } catch { return sum; }
    }, 0);
    this.onProgress({ fileName: asset.name, downloaded, total: asset.size, percent: Math.min(100, Math.round(downloaded / asset.size * 100)) });
  }
  private async parallelDownload(asset: UpdateAssetInfo, directory: string, file: string): Promise<void> {
    const partsDir = `${file}.parts`;
    fs.mkdirSync(partsDir, { recursive: true });
    const parts = createDownloadParts(asset.size, partsDir);
    const proxy = normalizeProxyUrl(this.proxyUrl() ?? '');
    const routes: DownloadRoute[] = proxy ? ['DIRECT', 'PROXY'] : ['DIRECT'];
    const speeds = (await Promise.all(routes.map(route => this.probe(asset.downloadUrl, route, proxy, directory)))).filter((item): item is RouteSpeed => item !== null);
    const selected = speeds.length ? fastestRoute(speeds) : 'DIRECT';
    const order = [selected, ...routes.filter(route => route !== selected)];
    let lastError: unknown = null;
    for (const route of order) {
      const timer = setInterval(() => this.reportParts(asset, parts), 300);
      try {
        const results = await Promise.allSettled(parts.map(part => this.downloadPart(asset.downloadUrl, route, proxy, part)));
        const failed = results.find((result): result is PromiseRejectedResult => result.status === 'rejected');
        if (failed) throw failed.reason;
        lastError = null;
        break;
      } catch (error) { lastError = error; }
      finally { clearInterval(timer); }
    }
    if (lastError) throw lastError;
    const temp = `${file}.download`;
    const output = fs.createWriteStream(temp, { flags: 'w' });
    const hash = crypto.createHash('sha512');
    try {
      let downloaded = 0;
      for (const part of parts) {
        for await (const chunk of fs.createReadStream(part.file)) {
          const buffer = Buffer.from(chunk);
          hash.update(buffer); downloaded += buffer.length;
          if (!output.write(buffer)) await once(output, 'drain');
        }
      }
      output.end(); await once(output, 'finish');
      if (downloaded !== asset.size) throw new Error(`安装包大小不一致：期望 ${asset.size} 字节，实际 ${downloaded} 字节。`);
      if (hash.digest('base64') !== asset.sha512) throw new Error('SHA-512 校验失败，已阻止打开损坏或被替换的安装包。');
      fs.renameSync(temp, file);
      fs.rmSync(partsDir, { recursive: true, force: true });
      this.onProgress({ fileName: asset.name, downloaded: asset.size, total: asset.size, percent: 100 });
    } catch (error) {
      output.destroy();
      try { fs.unlinkSync(temp); } catch { /* 临时文件可能尚未创建。 */ }
      if (/SHA-512|大小不一致/.test(error instanceof Error ? error.message : String(error))) fs.rmSync(partsDir, { recursive: true, force: true });
      throw error;
    }
  }
  async download(assetName: string): Promise<UpdateDownloadResult> {
    if (this.testMode) return { fileName: assetName, path: path.join(this.root, 'updates', assetName), verified: true };
    const latest = this.latest ?? await this.check();
    const asset = latest.asset;
    if (!asset || asset.name !== assetName) throw new Error('更新文件与最新 Release 不匹配，请重新检查更新。');
    const directory = path.join(this.root, 'updates');
    fs.mkdirSync(directory, { recursive: true });
    const file = path.join(directory, path.basename(asset.name));
    if (await this.validFile(file, asset)) {
      this.onProgress({ fileName: asset.name, downloaded: asset.size, total: asset.size, percent: 100 });
      return { fileName: asset.name, path: file, verified: true };
    }
    if (asset.size >= 8 * 1024 * 1024) {
      await this.parallelDownload(asset, directory, file);
      return { fileName: asset.name, path: file, verified: true };
    }
    const temp = `${file}.download`;
    const response = await fetchGithub(asset.downloadUrl, 300000);
    const hash = crypto.createHash('sha512');
    let downloaded = 0;
    const total = Number(response.headers.get('content-length')) || asset.size;
    const output = fs.createWriteStream(temp, { flags: 'w' });
    try {
      if (!response.body) throw new Error('GitHub 未返回安装包内容。');
      for await (const chunk of response.body as unknown as AsyncIterable<Uint8Array>) {
        const buffer = Buffer.from(chunk);
        hash.update(buffer); downloaded += buffer.length;
        if (!output.write(buffer)) await once(output, 'drain');
        this.onProgress({ fileName: asset.name, downloaded, total, percent: total ? Math.min(100, Math.round(downloaded / total * 100)) : 0 });
      }
      output.end(); await once(output, 'finish');
      if (downloaded !== asset.size) throw new Error(`安装包大小不一致：期望 ${asset.size} 字节，实际 ${downloaded} 字节。`);
      if (hash.digest('base64') !== asset.sha512) throw new Error('SHA-512 校验失败，已阻止打开损坏或被替换的安装包。');
      fs.renameSync(temp, file);
      return { fileName: asset.name, path: file, verified: true };
    } catch (error) {
      output.destroy();
      try { fs.unlinkSync(temp); } catch { /* 临时文件可能尚未创建。 */ }
      throw error;
    }
  }
}
