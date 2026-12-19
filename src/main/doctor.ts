import type { AppKey, AppStatus, CheckItem, GuardConfig, LocalAppInfo, NetworkLockStatus, SystemStatus, TrustedRegion } from '../shared/types';
import { regionKey, regionName } from '../shared/utils';
import type { PlatformAdapter } from './platform';
import type { EnvironmentProbe } from './probe';

export function buildChecks(
  key: AppKey, info: LocalAppInfo, running: number, config: GuardConfig, probe: EnvironmentProbe,
  system: SystemStatus, trusted: TrustedRegion | undefined, lock: NetworkLockStatus, acceptNewRegion = false,
): { checks: CheckItem[]; regionChanged: boolean } {
  const checks: CheckItem[] = [];
  const add = (name: string, status: CheckItem['status'], detail: string) => checks.push({ name, status, detail });
  const url = new URL(probe.proxyUrl);
  add('代理端口', probe.proxyOk ? 'PASS' : 'FAIL', probe.proxyOk ? `${url.hostname}:${url.port} 可连接` : `${url.hostname}:${url.port} 不可连接，请先启动代理客户端`);
  const ip = probe.ip;
  if (ip) {
    const matches = ip.country === config.expected.country && ip.timezone === config.expected.timezone;
    add('出口 IP', matches ? 'PASS' : 'FAIL', `${ip.ip} · ${regionName(ip)} · ${ip.timezone} · ${ip.org}${matches ? '' : `；要求 ${config.expected.country} / ${config.expected.timezone}`}`);
    if (probe.fraud?.score != null) add('IP 信誉', probe.fraud.score > config.ipPolicy.maxFraudScore ? 'FAIL' : 'PASS', `Fraud Score ${probe.fraud.score}/${config.ipPolicy.maxFraudScore}`);
    else add('IP 信誉', 'WARN', '信誉服务未返回评分，已跳过');
    if (probe.fraud?.hosting && config.ipPolicy.warnOnHosting) add('IP 类型', 'WARN', `标记为机房 / 托管网络（${probe.fraud.isp || '未知运营商'}）`);
    else if (probe.fraud?.proxyFlag && config.ipPolicy.warnOnProxyFlag) add('IP 类型', 'WARN', `标记为代理 / VPN（${probe.fraud.isp || '未知运营商'}）`);
    else add('IP 类型', 'PASS', `hosting=${String(probe.fraud?.hosting)} proxy=${String(probe.fraud?.proxyFlag)}`);
  } else add('出口 IP', 'FAIL', probe.proxyOk ? '无法通过代理读取出口 IP' : '代理不可用，跳过网络检测');
  if (probe.dns) {
    const countryText = `${probe.dns.country} ${probe.dns.geo}`.toLowerCase();
    const expected = `${config.expected.country} ${config.expected.countryName}`.toLowerCase();
    const matches = countryText.includes(config.expected.country.toLowerCase()) || expected.split(' ').some(value => value.length > 3 && countryText.includes(value));
    add('DNS 出口', matches ? 'PASS' : 'WARN', matches
      ? `${probe.dns.ip} · ${probe.dns.geo || probe.dns.country}`
      : `${probe.dns.ip} · ${probe.dns.geo || probe.dns.country}；检测站走直连时仅反映本机 DNS，受保护应用由 HTTP 代理远端解析`);
  } else add('DNS 出口', probe.proxyOk ? 'WARN' : 'FAIL', probe.proxyOk ? 'DNS 泄露检测未返回结果' : '代理不可用，跳过 DNS 检测');
  if (probe.skew != null) add('时钟偏差', Math.abs(probe.skew) > config.clock.maxSkewSeconds ? 'FAIL' : 'PASS', `${probe.skew} 秒（阈值 ${config.clock.maxSkewSeconds} 秒）`);
  else add('时钟偏差', probe.proxyOk ? 'WARN' : 'FAIL', probe.proxyOk ? '无法读取网络时间' : '代理不可用，跳过时钟检测');

  let regionChanged = false;
  if (ip) {
    if (trusted) {
      const oldKey = trusted.regionKey || regionKey(trusted);
      regionChanged = oldKey !== regionKey(ip) && !(oldKey === trusted.country && trusted.country === ip.country);
      add('地区一致', regionChanged && !acceptNewRegion ? 'WARN' : 'PASS', regionChanged
        ? `上次 ${regionName(trusted)}，本次 ${regionName(ip)}${acceptNewRegion ? '；已确认接受新地区' : '；启动前需确认'}`
        : `${regionName(ip)}${trusted.ip !== ip.ip ? '；IP 已变化，同地区自动允许' : ''}`);
    } else add('地区一致', 'INFO', `首次成功启动后记录 ${regionName(ip)}；同地区 IP 可变化`);
  }
  const timezoneMatches = system.timezone === system.expectedTimezone;
  add('系统时区', timezoneMatches ? 'PASS' : config.system.requireTimezoneMatch ? 'FAIL' : 'WARN', timezoneMatches ? system.timezone : `当前 ${system.timezone}，应为 ${system.expectedTimezone}`);
  if (system.culture === system.expectedCulture) add('系统区域', 'PASS', system.culture);
  else if (config.system.warnOnCultureMismatch) add('系统区域', 'WARN', `当前 ${system.culture}，建议 ${system.expectedCulture}；HTTP 语言已由启动参数对齐`);
  if (system.geoId != null) add('系统国家', system.geoId === system.expectedGeoId ? 'PASS' : 'WARN', `GeoId ${system.geoId}，建议 ${system.expectedGeoId}`);
  add('单实例', running ? 'WARN' : 'PASS', running ? `检测到 ${running} 个主进程，重启后新参数才会生效` : '未运行');
  add('应用版本', info.version ? 'PASS' : 'WARN', info.version || '无法读取版本');
  add('网络锁', 'INFO', lock.detail);
  if (probe.direct) add('直连出口', 'INFO', `${probe.direct.ip} · ${probe.direct.country} · ${probe.direct.org}`);
  return { checks, regionChanged };
}

export async function appStatus(
  key: AppKey, config: GuardConfig, platform: PlatformAdapter, probe: EnvironmentProbe,
  system: SystemStatus, trusted: TrustedRegion | undefined, lastVersion: string | undefined, lock: NetworkLockStatus,
): Promise<AppStatus> {
  const info = await platform.getAppInfo(key, config);
  const base: AppStatus = {
    key, name: config.apps[key].displayName, installed: info.installed, version: info.version,
    running: 0, lastVersion, trustedIp: trusted?.ip, trustedRegion: trusted ? regionName(trusted) : '',
    regionChanged: false, failures: 0, warnings: 0, checks: [], error: info.error ?? null,
  };
  if (!info.installed) {
    base.checks = [{ name: '应用安装', status: 'FAIL', detail: info.error ?? '应用未安装' }];
    base.failures = 1;
    return base;
  }
  const processes = await platform.getProcesses(key, config);
  base.running = processes.length;
  const result = buildChecks(key, info, base.running, config, probe, system, trusted, lock);
  base.checks = result.checks;
  base.regionChanged = result.regionChanged;
  base.failures = result.checks.filter(item => item.status === 'FAIL').length;
  base.warnings = result.checks.filter(item => item.status === 'WARN').length;
  return base;
}
