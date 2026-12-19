import { describe, expect, it } from 'vitest';
import { parseIp, parseTrace } from '../src/main/probe';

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
