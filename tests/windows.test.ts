import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { SystemProxySettings } from '../src/shared/types';

const powershellMock = vi.hoisted(() => vi.fn());
vi.mock('../src/main/process', async importOriginal => ({
  ...await importOriginal<typeof import('../src/main/process')>(),
  powershell: powershellMock,
}));

import { WindowsPlatform } from '../src/main/windows';

const settings: SystemProxySettings = {
  proxyEnabled: true, proxyServer: '127.0.0.1:15236', autoConfigUrl: '', bypass: [], env: {},
};

beforeEach(() => {
  powershellMock.mockReset();
  powershellMock.mockResolvedValue({ code: 0, stdout: '', stderr: '' });
});

describe('Windows 代理注册表设置', () => {
  it('仅在 PAC 值存在时删除，避免静默错误仍返回失败退出码', async () => {
    await new WindowsPlatform().applyProxy('http://127.0.0.1:15236', null, []);
    const script = powershellMock.mock.calls[0][0] as string;
    expect(script).toContain(`if($null -ne (Get-Item -Path $p).GetValue('AutoConfigUrl',$null)){Remove-ItemProperty`);
    expect(script).not.toContain('Remove-ItemProperty -Path $p -Name AutoConfigUrl -ErrorAction SilentlyContinue');
  });

  it('恢复代理设置时使用同样的安全删除逻辑', async () => {
    await new WindowsPlatform().restoreProxy(settings);
    expect(powershellMock).toHaveBeenCalledTimes(1);
    const script = powershellMock.mock.calls[0][0] as string;
    expect(script).toContain(`GetValue('AutoConfigUrl',$null)`);
    expect(script).toContain('Remove-ItemProperty -Path $p -Name AutoConfigUrl -ErrorAction Stop');
  });

  it('写入用户代理环境变量合并为一次 PowerShell 调用', async () => {
    await new WindowsPlatform().setUserProxy('http://127.0.0.1:15239', 'localhost,127.0.0.1');
    expect(powershellMock).toHaveBeenCalledTimes(1);
    const script = powershellMock.mock.calls[0][0] as string;
    expect(script).toContain(`'HTTP_PROXY','http://127.0.0.1:15239','User'`);
    expect(script).toContain(`'NO_PROXY','localhost,127.0.0.1','User'`);
  });

  it('恢复备份时在同一脚本中恢复环境变量并清空缺失项', async () => {
    await new WindowsPlatform().restoreProxy({ ...settings, env: { HTTP_PROXY: 'http://127.0.0.1:7890' } });
    expect(powershellMock).toHaveBeenCalledTimes(1);
    const script = powershellMock.mock.calls[0][0] as string;
    expect(script).toContain(`'HTTP_PROXY','http://127.0.0.1:7890','User'`);
    expect(script).toContain(`'HTTPS_PROXY',$null,'User'`);
  });
});
