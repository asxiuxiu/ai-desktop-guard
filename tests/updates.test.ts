import { describe, expect, it } from 'vitest';
import { compareVersions, metadataEntries } from '../src/main/updates';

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
});
