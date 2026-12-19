import { describe, expect, it } from 'vitest';
import { parseAutoConfigUrl } from '../src/main/darwin';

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
