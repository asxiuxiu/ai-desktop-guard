import { spawn } from 'node:child_process';
import net from 'node:net';
import { formatError } from '../shared/utils';

export interface RunOptions { timeout?: number; env?: NodeJS.ProcessEnv; allowNonZero?: boolean; input?: string }
export interface RunResult { code: number; stdout: string; stderr: string }

export function run(command: string, args: string[] = [], options: RunOptions = {}): Promise<RunResult> {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, {
      windowsHide: true, shell: false, env: { ...process.env, ...options.env },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    let stdout = '';
    let stderr = '';
    let settled = false;
    const finish = (callback: () => void) => { if (!settled) { settled = true; clearTimeout(timer); callback(); } };
    const timer = setTimeout(() => {
      child.kill('SIGKILL');
      finish(() => reject(new Error(`${command} 执行超时（${Math.round((options.timeout ?? 15000) / 1000)} 秒）`)));
    }, options.timeout ?? 15000);
    child.stdout.on('data', chunk => { if (stdout.length < 2_000_000) stdout += chunk.toString(); });
    child.stderr.on('data', chunk => { if (stderr.length < 500_000) stderr += chunk.toString(); });
    child.on('error', error => finish(() => reject(error)));
    child.on('close', code => finish(() => {
      const result = { code: code ?? 1, stdout: stdout.trim(), stderr: stderr.trim() };
      if (result.code !== 0 && !options.allowNonZero) reject(new Error(stderr || stdout || `${command} 退出码 ${result.code}`));
      else resolve(result);
    }));
    if (options.input) child.stdin.write(options.input);
    child.stdin.end();
  });
}

export const curlBinary = process.platform === 'win32' ? 'curl.exe' : 'curl';
export interface CurlOptions { proxy?: string; direct?: boolean; timeout?: number; headersOnly?: boolean; writeOut?: string; follow?: boolean }
export function curlArguments(url: string, options: CurlOptions = {}, platform = process.platform, tolerateOfflineRevocation = false): string[] {
  const timeout = options.timeout ?? 9;
  const args = ['-sS', '--max-time', String(timeout), '--connect-timeout', String(Math.min(5, timeout))];
  if (platform === 'win32' && tolerateOfflineRevocation) args.push('--ssl-no-revoke');
  if (options.follow) args.push('-L', '--max-redirs', '3');
  if (options.headersOnly) args.push('-I');
  if (options.proxy) args.push('--proxy', options.proxy);
  if (options.direct) args.push('--noproxy', '*');
  if (options.writeOut) args.push('-o', '-', '-w', options.writeOut);
  args.push(url);
  return args;
}
export function isWindowsRevocationOffline(error: unknown, platform = process.platform): boolean {
  return platform === 'win32' && /CRYPT_E_REVOCATION_OFFLINE|0x80092013/i.test(formatError(error));
}
export async function curl(url: string, options: CurlOptions = {}): Promise<string> {
  const timeout = options.timeout ?? 9;
  const runOptions = { timeout: (timeout + 2) * 1000 };
  try {
    const result = await run(curlBinary, curlArguments(url, options), runOptions);
    return result.stdout;
  } catch (error) {
    if (!isWindowsRevocationOffline(error)) throw error;
    const result = await run(curlBinary, curlArguments(url, options, process.platform, true), runOptions);
    return result.stdout;
  }
}

export function testTcp(host: string, port: number, timeoutMs = 1500): Promise<boolean> {
  return new Promise(resolve => {
    const socket = net.createConnection({ host: host.replace(/^\[|\]$/g, ''), port });
    const done = (ok: boolean) => { socket.destroy(); resolve(ok); };
    socket.setTimeout(timeoutMs);
    socket.once('connect', () => done(true));
    socket.once('timeout', () => done(false));
    socket.once('error', () => done(false));
  });
}

export function powershell(script: string, options: RunOptions = {}): Promise<RunResult> {
  const encoded = Buffer.from(`$ProgressPreference='SilentlyContinue';${script}`, 'utf16le').toString('base64');
  return run('powershell.exe', ['-NoProfile', '-NonInteractive', '-EncodedCommand', encoded], { timeout: 30000, ...options });
}

export async function safeRun(command: string, args: string[] = [], options: RunOptions = {}): Promise<RunResult> {
  try { return await run(command, args, { ...options, allowNonZero: true }); }
  catch (error) { return { code: -1, stdout: '', stderr: formatError(error) }; }
}

export function jsonParse<T>(value: string, fallback: T): T {
  try { return JSON.parse(value) as T; } catch { return fallback; }
}
