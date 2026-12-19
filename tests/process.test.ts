import { describe, expect, it } from 'vitest';
import { curlArguments, isWindowsRevocationOffline } from '../src/main/process';

describe('curl 参数', () => {
  it('仅在 Windows 吊销服务器离线重试时调整吊销检查', () => {
    expect(curlArguments('https://example.com', {}, 'win32')).not.toContain('--ssl-no-revoke');
    expect(curlArguments('https://example.com', {}, 'win32', true)).toContain('--ssl-no-revoke');
    expect(curlArguments('https://example.com', {}, 'darwin', true)).not.toContain('--ssl-no-revoke');
  });

  it('只识别 Windows 吊销服务器离线错误', () => {
    expect(isWindowsRevocationOffline(new Error('curl: (35) schannel: CRYPT_E_REVOCATION_OFFLINE (0x80092013)'), 'win32')).toBe(true);
    expect(isWindowsRevocationOffline(new Error('curl: (35) schannel: 0x80092013'), 'win32')).toBe(true);
    expect(isWindowsRevocationOffline(new Error('SSL certificate problem: unable to get local issuer certificate'), 'win32')).toBe(false);
    expect(isWindowsRevocationOffline(new Error('CRYPT_E_REVOCATION_OFFLINE'), 'darwin')).toBe(false);
  });

  it('保留代理、直连和响应头选项', () => {
    expect(curlArguments('https://example.com', { proxy: 'http://127.0.0.1:15236', headersOnly: true }, 'win32', true)).toEqual(expect.arrayContaining([
      '--proxy', 'http://127.0.0.1:15236', '-I', '--ssl-no-revoke',
    ]));
    expect(curlArguments('https://example.com', { direct: true }, 'win32')).toEqual(expect.arrayContaining(['--noproxy', '*']));
  });
});
