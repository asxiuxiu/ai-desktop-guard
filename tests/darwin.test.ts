import { describe, expect, it } from 'vitest';
import { parseAutoConfigUrl } from '../src/main/darwin';
import { normalizeLocale } from '../src/shared/utils';

describe('macOS 网络设置解析', () => {
  it('关闭 PAC 时返回空地址', () => {
    expect(parseAutoConfigUrl('URL: Enabled: No\nEnabled: Yes')).toBe('');
  });
  it('保留 PAC 地址但已关闭时仍返回空地址', () => {
    expect(parseAutoConfigUrl('URL: http://127.0.0.1:15238/proxy.pac\nEnabled: No')).toBe('');
  });
  it('保留已启用的 PAC 地址', () => {
    expect(parseAutoConfigUrl('URL: http://127.0.0.1:15238/proxy.pac\nEnabled: Yes')).toBe('http://127.0.0.1:15238/proxy.pac');
  });
});

describe('系统区域格式', () => {
  it('统一 macOS 下划线区域格式', () => {
    expect(normalizeLocale('en_US\n')).toBe('en-US');
    expect(normalizeLocale('zh_CN')).toBe('zh-CN');
  });
  it('保留 Windows 连字符区域格式', () => {
    expect(normalizeLocale('en-US')).toBe('en-US');
  });
});
