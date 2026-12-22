import { beforeEach, describe, expect, it, vi } from 'vitest';

const curlMock = vi.hoisted(() => vi.fn());
vi.mock('../src/main/process', async importOriginal => ({
  ...await importOriginal<typeof import('../src/main/process')>(),
  curl: curlMock,
}));

import { firstIp, parseIp, parseTrace } from '../src/main/probe';

const proxy = 'http://127.0.0.1:15236';
const geoPayload = JSON.stringify({ status: 'success', query: '203.0.113.9', countryCode: 'US', country: 'United States', regionName: 'California', timezone: 'America/Los_Angeles', isp: 'Example ISP' });

beforeEach(() => {
  curlMock.mockReset();
});

describe('出口 IP 响应解析', () => {
  it('兼容 ipwho 的嵌套时区与运营商对象', () => {
    const info = parseIp('ipwho', JSON.stringify({
      success: true, ip: '203.0.113.1', country_code: 'US', country: 'United States', region: 'California', city: 'Los Angeles',
      timezone: { id: 'America/Los_Angeles' }, org: { name: 'Example Network' },
    }));
    expect(info).toMatchObject({ country: 'US', region: 'California', timezone: 'America/Los_Angeles', org: 'Example Network' });
  });
  it('兼容 connection 对象并拒绝失败响应', () => {
    const info = parseIp('ipwho', JSON.stringify({ success: true, ip: '203.0.113.2', country_code: 'US', timezone: {}, connection: { org: 'Example ISP' } }));
    expect(info?.org).toBe('Example ISP');
    expect(info?.timezone).toBe('');
    expect(parseIp('ipwho', JSON.stringify({ success: false }))).toBeNull();
  });
  it('解析 Cloudflare 真实出口并拒绝无效内容', () => {
    expect(parseTrace('fl=12f882\nip=23.165.184.172\ncolo=LAX\nloc=US\n')).toEqual({ ip: '23.165.184.172', country: 'US' });
    expect(parseTrace('<html>Access denied</html>')).toBeNull();
    expect(parseTrace('ip=203.0.113.1\nloc=CN1')).toBeNull();
  });
});

describe('代理出口并发探测', () => {
  it('并发请求三个 trace，归属地查询走代理而非直连，不再串行重复多轮', async () => {
    curlMock.mockImplementation(async (url: string, options: Record<string, unknown>) => {
      if (url.endsWith('/cdn-cgi/trace')) {
        await new Promise(resolve => setTimeout(resolve, url.includes('cloudflare') ? 5 : 30));
        return url.includes('claude') ? '<html>nope</html>' : 'ip=203.0.113.9\nloc=US\n';
      }
      expect(options.proxy).toBe(proxy);
      expect(options.direct).toBeUndefined();
      expect(options.timeout).toBeLessThanOrEqual(4);
      return geoPayload;
    });
    const info = await firstIp(proxy, false, 6);
    expect(info).toMatchObject({ ip: '203.0.113.9', country: 'US', timezone: 'America/Los_Angeles' });
    const urls = curlMock.mock.calls.map(call => call[0] as string);
    expect(urls.filter(url => url.endsWith('/cdn-cgi/trace'))).toHaveLength(3);
  });

  it('trace 全部失败时回退到代理查询通用接口，且单次超时收紧', async () => {
    curlMock.mockImplementation(async (url: string, options: Record<string, unknown>) => {
      if (url.endsWith('/cdn-cgi/trace')) throw new Error('trace failed');
      expect(options.proxy).toBe(proxy);
      expect(options.timeout).toBeLessThanOrEqual(6);
      return geoPayload;
    });
    const info = await firstIp(proxy, false, 12);
    expect(info).toMatchObject({ ip: '203.0.113.9', country: 'US' });
  });
});
