import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import type { GithubStatus, GithubTest, GuardConfig } from '../shared/types';
import { run, safeRun, testTcp } from './process';
import type { Store } from './store';

const begin = '# >>> AI Desktop Guard >>>';
const end = '# <<< AI Desktop Guard <<<';
const gitSettings = ['http.proxy', 'https.proxy', 'http.lowSpeedLimit', 'http.lowSpeedTime', 'protocol.version'];
interface GithubBackup { active: boolean; capturedAt: string; git: Record<string, string | null>; sshConfigExisted: boolean; sshConfig: string }

export class GithubService {
  constructor(private readonly store: Store, private readonly activeProxy: () => string) {}
  private sshPath(): string { return path.join(os.homedir(), '.ssh', 'config'); }
  private async gitGet(name: string): Promise<string> { return (await safeRun('git', ['config', '--global', '--get', name])).stdout; }
  private async gitSet(name: string, value: string | null): Promise<void> {
    if (value) await run('git', ['config', '--global', name, value]);
    else await safeRun('git', ['config', '--global', '--unset-all', name]);
  }
  async status(config = this.store.getConfig()): Promise<GithubStatus> {
    let ssh = '';
    try { ssh = fs.readFileSync(this.sshPath(), 'utf8'); } catch { /* 首次优化时创建。 */ }
    const backup = this.store.readJson<GithubBackup | null>('github-backup.json', null);
    const [gitInstalled, httpProxy, httpsProxy] = await Promise.all([
      safeRun('git', ['--version']).then(result => result.code === 0), this.gitGet('http.proxy'), this.gitGet('https.proxy'),
    ]);
    return {
      gitInstalled,
      proxy: this.activeProxy(), httpProxy, httpsProxy,
      sshOptimized: ssh.includes(begin) && ssh.includes(end), backupExists: Boolean(backup),
      lastTest: this.store.readJson<GithubTest | null>('github-test.json', null),
    };
  }
  private async connectCommand(proxy: URL): Promise<string> {
    const address = `${proxy.hostname}:${proxy.port}`;
    if (process.platform === 'darwin') return `nc -X connect -x ${address} %h %p`;
    const where = await safeRun('where.exe', ['git']);
    const candidates: string[] = [];
    const git = where.stdout.split(/\r?\n/)[0];
    if (git) candidates.push(path.join(path.dirname(path.dirname(git)), 'mingw64', 'bin', 'connect.exe'));
    if (process.env.ProgramFiles) candidates.push(path.join(process.env.ProgramFiles, 'Git', 'mingw64', 'bin', 'connect.exe'));
    const connect = candidates.find(candidate => fs.existsSync(candidate));
    if (!connect) throw new Error('没有找到 Git for Windows 自带的 connect.exe，无法配置 SSH 代理。');
    return `"${connect.replace(/\\/g, '/')}" -H ${address} %h %p`;
  }
  async syncProxy(proxyUrl: string | null): Promise<void> {
    const backup = this.store.readJson<GithubBackup | null>('github-backup.json', null);
    if (!backup?.active) return;
    const [httpProxy, httpsProxy] = await Promise.all([this.gitGet('http.proxy'), this.gitGet('https.proxy')]);
    if ((proxyUrl ?? '') !== httpProxy || (proxyUrl ?? '') !== httpsProxy) {
      await this.gitSet('http.proxy', proxyUrl);
      await this.gitSet('https.proxy', proxyUrl);
    }
    if (proxyUrl) {
      const address = (() => { const u = new URL(proxyUrl); return `${u.hostname}:${u.port}`; })();
      try {
        const current = fs.readFileSync(this.sshPath(), 'utf8');
        const next = current.replace(new RegExp(`(${begin}[\\s\\S]*?${end})`, 'g'), block => block.replace(/(-H|-x)\s+\S+\s+%h %p/g, `$1 ${address} %h %p`));
        if (next !== current) fs.writeFileSync(this.sshPath(), next, { mode: 0o600 });
      } catch { /* SSH 配置未创建时跳过。 */ }
    }
  }
  async optimize(): Promise<GithubTest> {
    const config = this.store.getConfig();
    const proxyUrl = this.activeProxy();
    const proxy = new URL(proxyUrl);
    if (!await testTcp(proxy.hostname, Number(proxy.port), 1500)) throw new Error('代理端口不可连接，请先启动代理客户端。');
    const proxyCommand = await this.connectCommand(proxy);
    let backup = this.store.readJson<GithubBackup | null>('github-backup.json', null);
    if (!backup?.active) {
      const git: Record<string, string | null> = {};
      for (const name of gitSettings) git[name] = (await this.gitGet(name)) || null;
      let sshConfig = ''; let existed = false;
      try { sshConfig = fs.readFileSync(this.sshPath(), 'utf8'); existed = true; } catch { /* 新配置。 */ }
      backup = { active: true, capturedAt: new Date().toISOString(), git, sshConfigExisted: existed, sshConfig };
      this.store.writeJson('github-backup.json', backup);
    }
    for (const [name, value] of Object.entries({ 'http.proxy': proxyUrl, 'https.proxy': proxyUrl, 'http.lowSpeedLimit': '1000', 'http.lowSpeedTime': '30', 'protocol.version': '2' })) await this.gitSet(name, value);
    let current = '';
    try { current = fs.readFileSync(this.sshPath(), 'utf8'); } catch { /* 新配置。 */ }
    const block = `${begin}\nHost github.com\n  HostName ssh.github.com\n  Port 443\n  User git\n  ProxyCommand ${proxyCommand}\n  ConnectTimeout 12\n  ServerAliveInterval 30\n  ServerAliveCountMax 3\n  StrictHostKeyChecking accept-new\n${end}\n\n`;
    const withoutManaged = current.replace(new RegExp(`${begin.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}[\\s\\S]*?${end.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\n?`, 'g'), '');
    fs.mkdirSync(path.dirname(this.sshPath()), { recursive: true, mode: 0o700 });
    fs.writeFileSync(this.sshPath(), block + withoutManaged, { mode: 0o600 });
    this.store.log('github-optimize', { proxy: proxyUrl, ssh: 'ssh.github.com:443' });
    return this.test();
  }
  async restore(): Promise<void> {
    const backup = this.store.readJson<GithubBackup | null>('github-backup.json', null);
    if (!backup) throw new Error('没有找到 GitHub 优化前的备份。');
    for (const name of gitSettings) await this.gitSet(name, backup.git[name] ?? null);
    if (backup.sshConfigExisted) fs.writeFileSync(this.sshPath(), backup.sshConfig, { mode: 0o600 });
    else { try { fs.unlinkSync(this.sshPath()); } catch { /* 已不存在。 */ } }
    backup.active = false;
    this.store.writeJson('github-backup.json', backup);
    this.store.log('github-restore');
  }
  async test(): Promise<GithubTest> {
    const config = this.store.getConfig();
    const [{ value: https, ms: httpsMs }, { value: ssh, ms: sshMs }] = await Promise.all([
      (async () => { const started = Date.now(); const value = await safeRun('git', ['ls-remote', 'https://github.com/git/git.git', 'HEAD'], { timeout: 30000 }); return { value, ms: Date.now() - started }; })(),
      (async () => { const started = Date.now(); const value = await safeRun('ssh', ['-T', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=12', 'git@github.com'], { timeout: 20000 }); return { value, ms: Date.now() - started }; })(),
    ]);
    const output = `${ssh.stdout}\n${ssh.stderr}`;
    const status = await this.status(config);
    const result: GithubTest = {
      at: new Date().toISOString(), httpsOk: https.code === 0 && Boolean(https.stdout), httpsMs,
      sshOk: /successfully authenticated/i.test(output), sshMs, proxy: this.activeProxy(),
      sshRoute: status.sshOptimized ? 'ssh.github.com:443 via proxy' : 'github.com:22 direct',
      ok: https.code === 0 && /successfully authenticated/i.test(output),
      detail: https.code === 0 ? (/successfully authenticated/i.test(output) ? 'HTTPS 与 SSH 认证均成功' : 'HTTPS 成功；SSH 未通过认证或当前无可用密钥') : 'HTTPS 请求失败，请检查 Git 代理与网络',
    };
    this.store.writeJson('github-test.json', result);
    this.store.log('github-test', { ok: result.ok, httpsMs, sshMs });
    return result;
  }
}
