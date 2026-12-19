import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { UpdateService } from '../src/main/updates';

let root: string;
beforeEach(() => { root = fs.mkdtempSync(path.join(os.tmpdir(), 'aiguard-update-')); });
afterEach(() => { vi.unstubAllGlobals(); fs.rmSync(root, { recursive: true, force: true }); });

function releaseResponse(content: Buffer, sha512: string): Map<string, Response> {
  const metadata = `version: 4.1.0\nfiles:\n  - url: ai-desktop-guard-4.1.0-mac-x64.dmg\n    sha512: ignored==\n    size: 3\n  - url: ai-desktop-guard-4.1.0-mac-arm64.dmg\n    sha512: ${sha512}\n    size: ${content.length}\n`;
  const release = {
    tag_name: 'v4.1.0', name: 'v4.1.0', body: '测试更新', published_at: new Date().toISOString(),
    assets: [
      { name: 'latest-mac.yml', size: metadata.length, browser_download_url: 'https://github.com/asxiuxiu/ai-desktop-guard/releases/download/v4.1.0/latest-mac.yml' },
      { name: 'ai-desktop-guard-4.1.0-mac-x64.dmg', size: 3, browser_download_url: 'https://github.com/asxiuxiu/ai-desktop-guard/releases/download/v4.1.0/ai-desktop-guard-4.1.0-mac-x64.dmg' },
      { name: 'ai-desktop-guard-4.1.0-mac-arm64.dmg', size: content.length, browser_download_url: 'https://github.com/asxiuxiu/ai-desktop-guard/releases/download/v4.1.0/ai-desktop-guard-4.1.0-mac-arm64.dmg' },
    ],
  };
  return new Map([
    ['https://api.github.com/repos/asxiuxiu/ai-desktop-guard/releases/latest', new Response(JSON.stringify(release), { status: 200 })],
    ['https://github.com/asxiuxiu/ai-desktop-guard/releases/download/v4.1.0/latest-mac.yml', new Response(metadata, { status: 200 })],
    ['https://github.com/asxiuxiu/ai-desktop-guard/releases/download/v4.1.0/ai-desktop-guard-4.1.0-mac-arm64.dmg', new Response(content.toString('utf8'), { status: 200 })],
  ]);
}

describe('更新下载与校验', () => {
  it('选择 arm64 安装包、验证 SHA-512 并复用已下载文件', async () => {
    const content = Buffer.from('signed-update-content');
    const sha512 = crypto.createHash('sha512').update(content).digest('base64');
    const responses = releaseResponse(content, sha512);
    const fetchMock = vi.fn(async (url: string | URL | Request) => responses.get(String(url)) ?? new Response('not found', { status: 404 }));
    vi.stubGlobal('fetch', fetchMock);
    const progress: number[] = [];
    const service = new UpdateService('4.0.0', 'darwin', 'arm64', root, false, value => progress.push(value.percent));
    const info = await service.check();
    expect(info.available).toBe(true);
    expect(info.asset?.name).toBe('ai-desktop-guard-4.1.0-mac-arm64.dmg');
    const downloaded = await service.download(info.asset!.name);
    expect(fs.readFileSync(downloaded.path)).toEqual(content);
    expect(progress.at(-1)).toBe(100);
    const calls = fetchMock.mock.calls.length;
    await service.download(info.asset!.name);
    expect(fetchMock.mock.calls.length).toBe(calls);
  });
  it('校验失败时阻止安装包落盘', async () => {
    const content = Buffer.from('tampered-content');
    const responses = releaseResponse(content, 'invalid-sha512==');
    vi.stubGlobal('fetch', vi.fn(async (url: string | URL | Request) => responses.get(String(url)) ?? new Response('not found', { status: 404 })));
    const service = new UpdateService('4.0.0', 'darwin', 'arm64', root);
    const info = await service.check();
    await expect(service.download(info.asset!.name)).rejects.toThrow('SHA-512');
    expect(fs.existsSync(path.join(root, 'updates', info.asset!.name))).toBe(false);
  });
});
