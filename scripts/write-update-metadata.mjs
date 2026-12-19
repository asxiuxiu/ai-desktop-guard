import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const tag = process.env.GITHUB_REF_NAME ?? process.argv[2];
if (!tag) throw new Error('缺少版本标签，例如 v4.0.0');
const version = tag.replace(/^v/, '');
const directory = path.resolve('release');
const entries = fs.readdirSync(directory).filter(name => name.startsWith(`ai-desktop-guard-${version}-`)).map(name => {
  const file = path.join(directory, name);
  const sha512 = crypto.createHash('sha512').update(fs.readFileSync(file)).digest('base64');
  return { name, size: fs.statSync(file).size, sha512 };
});
const yaml = entries => `version: ${version}\nfiles:\n${entries.map(entry => `  - url: ${entry.name}\n    sha512: ${entry.sha512}\n    size: ${entry.size}`).join('\n')}\n`;
const mac = entries.filter(entry => entry.name.includes('-mac-') && /\.(dmg|zip)$/.test(entry.name));
const windows = entries.filter(entry => entry.name.includes('-win-') && entry.name.endsWith('.exe'));
if (!mac.some(entry => entry.name.endsWith('mac-x64.dmg')) || !mac.some(entry => entry.name.endsWith('mac-arm64.dmg')) || !windows.some(entry => entry.name.endsWith('win-x64.exe'))) throw new Error('发布目录缺少 macOS x64、macOS arm64 或 Windows x64 安装包。');
const defaultMac = mac.find(entry => entry.name.endsWith('mac-x64.zip')) ?? mac[0];
fs.writeFileSync(path.join(directory, 'latest-mac.yml'), `${yaml(mac)}path: ${defaultMac.name}\nsha512: ${defaultMac.sha512}\nreleaseDate: '${new Date().toISOString()}'\n`);
const defaultWin = windows.find(entry => entry.name.endsWith('win-x64.exe'));
if (!defaultWin) throw new Error('缺少 Windows 默认更新文件。');
fs.writeFileSync(path.join(directory, 'latest.yml'), `${yaml([defaultWin])}path: ${defaultWin.name}\nsha512: ${defaultWin.sha512}\nreleaseDate: '${new Date().toISOString()}'\n`);
console.log(`已生成 ${mac.length} 个 macOS 与 ${windows.length} 个 Windows 更新校验条目。`);
