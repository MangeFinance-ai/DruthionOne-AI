// @vitest-environment node
import { describe, expect, it } from 'vitest'
import { assertPublicHttpsUrl, isNonPublicIp } from './fetch-guard'

describe('assertPublicHttpsUrl', () => {
  it('accepts a normal https address', () => {
    expect(assertPublicHttpsUrl('https://jobs.example.com/feed.xml').hostname).toBe('jobs.example.com')
    expect(assertPublicHttpsUrl('https://jobs.example.com:443/x').hostname).toBe('jobs.example.com')
  })
  it.each([
    ['http scheme', 'http://jobs.example.com/'],
    ['file scheme', 'file:///etc/passwd'],
    ['credentials', 'https://user:pw@jobs.example.com/'],
    ['other port', 'https://jobs.example.com:8443/'],
    ['single-label host', 'https://intranet/'],
    ['localhost', 'https://localhost/'],
    ['sub.localhost', 'https://app.localhost/'],
    ['.internal', 'https://metadata.google.internal/'],
    ['.local', 'https://printer.local/'],
    ['IPv4 literal', 'https://10.0.0.1/'],
    ['short IPv4', 'https://127.1/'],
    ['decimal IPv4', 'https://2130706433/'],
    ['hex IPv4', 'https://0x7f000001/'],
    ['IPv6 literal', 'https://[::1]/'],
    ['not a URL', 'jobs.example.com/feed'],
  ])('refuses %s', (_name, url) => {
    expect(() => assertPublicHttpsUrl(url)).toThrow()
  })
})

describe('isNonPublicIp', () => {
  it.each(['10.1.2.3', '127.0.0.1', '169.254.169.254', '172.16.0.1', '172.31.255.255', '192.168.1.1', '0.0.0.0', '100.64.0.1', '224.0.0.1', '255.255.255.255', '::1', '::', 'fe80::1', 'fc00::1', 'fd12::1', '::ffff:127.0.0.1', '::ffff:10.0.0.1', 'ff02::1', 'abc', '999.1.1.1'])('%s is not public', (ip) => {
    expect(isNonPublicIp(ip)).toBe(true)
  })
  it.each(['8.8.8.8', '1.1.1.1', '172.32.0.1', '172.15.255.255', '93.184.216.34', '2606:4700:4700::1111', '::ffff:8.8.8.8'])('%s is public', (ip) => {
    expect(isNonPublicIp(ip)).toBe(false)
  })
})
