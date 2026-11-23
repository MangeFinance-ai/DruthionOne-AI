// SSRF guard for retrieve-jobs. A source URL is typed by an organization user, so the function must never be usable to reach the platform's
// own network. Every hop of every fetch (the first request and each redirect) goes through these checks.
//
// ⚠️ CEILING (ponytail): the host is resolved here, then fetch() resolves it again. A DNS server that answers differently the second time
//    (DNS rebinding) could slip past. Closing that needs a fetch that pins the resolved address, which the Edge runtime does not offer.
//    Mitigations in place: https only on port 443, no credentials in the URL, no IP literals, no single-label or internal-looking host names,
//    every resolved A/AAAA address must be public, redirects re-checked, and the function holds no service-role key and reads nothing but the
//    response body it parses. Upgrade path: fetch through an egress proxy that blocks private ranges.

const BLOCKED_SUFFIXES = ['.localhost', '.local', '.internal', '.lan', '.home', '.corp', '.intranet', '.arpa']

/** Throws a short, fixed-text Error if the URL may not be fetched. Returns the parsed URL. */
export function assertPublicHttpsUrl(raw: string): URL {
  let u: URL
  try { u = new URL(raw) } catch { throw new Error('The address is not a valid web address.') }
  if (u.protocol !== 'https:') throw new Error('Only https:// addresses can be retrieved.')
  if (u.username || u.password) throw new Error('Addresses with a user name or password are not allowed.')
  if (u.port && u.port !== '443') throw new Error('Only the standard https port is allowed.')
  const host = u.hostname.toLowerCase().replace(/\.$/, '')
  if (!host.includes('.')) throw new Error('The host name is not a public name.')
  if (host.startsWith('[') || host.includes(':')) throw new Error('IP addresses are not allowed; use the host name.')
  if (/^[0-9.]+$/.test(host) || /^0x[0-9a-f]+$/i.test(host)) throw new Error('IP addresses are not allowed; use the host name.')
  if (host === 'localhost' || BLOCKED_SUFFIXES.some((s) => host.endsWith(s))) throw new Error('The host name is not a public name.')
  return u
}

/** True when an IPv4 / IPv6 address text is NOT a public address (private, loopback, link-local, metadata, multicast, reserved, mapped). */
export function isNonPublicIp(ip: string): boolean {
  const s = ip.trim().toLowerCase()
  const v4 = s.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/)
  if (v4) {
    const [a, b] = [Number(v4[1]), Number(v4[2])]
    if ([a, b, Number(v4[3]), Number(v4[4])].some((n) => n > 255)) return true
    return a === 0 || a === 10 || a === 127 || a >= 224
      || (a === 100 && b >= 64 && b <= 127) || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31)
      || (a === 192 && b === 168) || (a === 192 && b === 0) || (a === 198 && (b === 18 || b === 19))
  }
  if (!s.includes(':')) return true                                   // not an address at all: refuse
  const mapped = s.match(/^::ffff:(\d{1,3}(?:\.\d{1,3}){3})$/)
  if (mapped) return isNonPublicIp(mapped[1])
  if (s === '::' || s === '::1') return true
  const first = parseInt(s.split(':')[0] || '0', 16)
  return (first & 0xfe00) === 0xfc00                                  // fc00::/7 unique local
    || (first & 0xffc0) === 0xfe80                                    // fe80::/10 link local
    || (first & 0xff00) === 0xff00                                    // multicast
    || s.startsWith('64:ff9b:') || s.startsWith('2001:db8:') || s.startsWith('100::')
}
