import { beforeEach, describe, expect, it, vi } from 'vitest';

const powershellMock = vi.hoisted(() => vi.fn());
const safeRunMock = vi.hoisted(() => vi.fn().mockResolvedValue({ code: 0, stdout: '', stderr: '' }));
vi.mock('../src/main/process', async importOriginal => ({
  ...await importOriginal<typeof import('../src/main/process')>(),
  powershell: powershellMock,
  safeRun: safeRunMock,
}));

import { WindowsPlatform } from '../src/main/windows';

beforeEach(() => {
  powershellMock.mockReset();
  powershellMock.mockResolvedValue({ code: 0, stdout: '', stderr: '' });
});

describe('Windows 用户环境代理设置', () => {
  it('写入用户代理环境变量合并为一次 PowerShell 调用且仅变化时单次广播', async () => {
    await new WindowsPlatform().setUserProxy('http://127.0.0.1:7897', 'localhost,127.0.0.1');
    expect(powershellMock).toHaveBeenCalledTimes(1);
    const script = powershellMock.mock.calls[0][0] as string;
    expect(script).toContain(`$ep='HKCU:\\Environment'`);
    expect(script).toContain(`-Name 'HTTP_PROXY' -Value 'http://127.0.0.1:7897'`);
    expect(script).toContain(`-Name 'NO_PROXY' -Value 'localhost,127.0.0.1'`);
    expect(script).not.toContain(`,'User')`);
    expect(script).toContain('SendMessageTimeout');
  });

  it('写入环境变量时不修改 Internet Settings 系统代理或 PAC', async () => {
    await new WindowsPlatform().setUserProxy('http://127.0.0.1:7897');
    const script = powershellMock.mock.calls[0][0] as string;
    expect(script).not.toContain('Internet Settings');
    expect(script).not.toContain('AutoConfigUrl');
    expect(script).not.toContain('ProxyServer');
  });

  it('进程枚举只统计主进程，排除 --type= 子进程', async () => {
    powershellMock.mockResolvedValueOnce({
      code: 0, stderr: '',
      stdout: [
        '100|"C:\\Program Files\\WindowsApps\\OpenAI.Codex_x\\app\\ChatGPT.exe" --proxy-server=http://127.0.0.1:7897',
        '101|"C:\\Program Files\\WindowsApps\\OpenAI.Codex_x\\app\\ChatGPT.exe" --type=gpu-process',
        '102|"C:\\Program Files\\WindowsApps\\OpenAI.Codex_x\\app\\ChatGPT.exe" --type=renderer',
      ].join('\r\n'),
    });
    const config = new (await import('../src/main/store')).Store().getConfig();
    const processes = await new WindowsPlatform().getProcesses('codex', config);
    expect(processes.map(item => item.pid)).toEqual([100]);
  });
});
