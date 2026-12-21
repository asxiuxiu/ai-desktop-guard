import { describe, expect, it } from 'vitest';
import { compareVersions, createDownloadParts, fastestRoute, metadataEntries } from '../src/main/updates';

describe('GitHub 更新检查', () => {
  it('按语义化版本判断更新', () => {
    expect(compareVersions('4.1.0', '4.0.0')).toBe(1);
    expect(compareVersions('v4.0.1', '4.0.0')).toBe(1);
    expect(compareVersions('4.0.0', '4.0.0')).toBe(0);
    expect(compareVersions('3.9.9', '4.0.0')).toBe(-1);
    expect(compareVersions('4.0.0-beta.2', '4.0.0')).toBe(-1);
  });
  it('从 electron-builder 元数据读取各架构校验值', () => {
    const entries = metadataEntries(`version: 4.1.0\nfiles:\n  - url: ai-desktop-guard-4.1.0-mac-x64.dmg\n    sha512: abc123==\n    size: 100\n  - url: ai-desktop-guard-4.1.0-mac-arm64.dmg\n    sha512: def456==\n    size: 200\n`);
    expect(entries).toHaveLength(2);
    expect(entries[1]).toEqual({ name: 'ai-desktop-guard-4.1.0-mac-arm64.dmg', sha512: 'def456==', size: 200 });
  });
  it('按真实吞吐选路并完整覆盖安装包分段', () => {
    expect(fastestRoute([{ route: 'DIRECT', bytesPerSecond: 83_000 }, { route: 'PROXY', bytesPerSecond: 856_000 }])).toBe('PROXY');
    expect(fastestRoute([{ route: 'DIRECT', bytesPerSecond: 900_000 }, { route: 'PROXY', bytesPerSecond: 100_000 }])).toBe('DIRECT');
    const parts = createDownloadParts(105_890_841, '/tmp/update-parts');
    expect(parts).toHaveLength(8);
    expect(parts[0].start).toBe(0);
    expect(parts.at(-1)!.end).toBe(105_890_840);
    expect(parts.reduce((sum, part) => sum + part.end - part.start + 1, 0)).toBe(105_890_841);
    for (let index = 1; index < parts.length; index++) expect(parts[index].start).toBe(parts[index - 1].end + 1);
  });
});
