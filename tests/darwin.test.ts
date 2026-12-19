import { describe, expect, it } from 'vitest';
import { parseAutoConfigUrl, parseAutoTimezonePreference, timezoneFromLocaltime } from '../src/main/darwin';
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

describe('系统时区读取与自动时区识别', () => {
  it('从 /etc/localtime 真实路径解析时区', () => {
    expect(timezoneFromLocaltime('/var/db/timezone/tz/2026f.1.0/zoneinfo/America/Los_Angeles')).toBe('America/Los_Angeles');
    expect(timezoneFromLocaltime('/var/db/timezone/zoneinfo/Asia/Shanghai')).toBe('Asia/Shanghai');
    expect(timezoneFromLocaltime('/some/other/path')).toBe('');
  });
  it('识别 macOS 自动时区偏好值', () => {
    expect(parseAutoTimezonePreference('1\n')).toBe(true);
    expect(parseAutoTimezonePreference('true')).toBe(true);
    expect(parseAutoTimezonePreference('0')).toBe(false);
    expect(parseAutoTimezonePreference('')).toBe(false);
  });
});
