import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { once } from 'node:events';
import type { UpdateAssetInfo, UpdateCheckResult, UpdateDownloadResult, UpdateProgress } from '../shared/types';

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
  constructor(private readonly currentVersion: string, private readonly platform: 'darwin' | 'win32', private readonly arch: string, private readonly root: string, private readonly testMode = false, private readonly onProgress: (progress: UpdateProgress) => void = () => {}) {}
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
      hash.update(fs.readFileSync(file));
      return hash.digest('base64') === asset.sha512;
    } catch { return false; }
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
