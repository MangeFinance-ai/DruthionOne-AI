import { assertPublicHttpsUrl, isNonPublicIp } from './fetch-guard.ts'

export const MAX_BYTES = 1_500_000
export const MAX_REDIRECTS = 3
export const TIMEOUT_MS = 10_000
const ALLOWED_TYPES = /(xml|rss|atom|html)/i

export type Deps = {
  fetch: (url: string, init: RequestInit) => Promise<Response>
  /** A and AAAA answers for a host name; an empty list means "could not resolve". */
  resolve: (host: string) => Promise<string[]>
}
export type Fetched = { finalUrl: string; contentType: string; text: string }

/** Fixed-text failure: the message is safe to show to the user and never carries provider text or response content. */
export class RetrievalError extends Error {}

async function readCapped(res: Response): Promise<string> {
  const declared = Number(res.headers.get('content-length') ?? 0)
  if (declared > MAX_BYTES) throw new RetrievalError('The page is larger than 1.5 MB.')
  if (!res.body) return ''
  const reader = res.body.getReader()
  const chunks: Uint8Array[] = []
  let total = 0
  for (;;) {
    const { done, value } = await reader.read()
    if (done) break
    total += value.byteLength
    if (total > MAX_BYTES) { await reader.cancel(); throw new RetrievalError('The page is larger than 1.5 MB.') }
    chunks.push(value)
  }
  const all = new Uint8Array(total)
  let off = 0
  for (const c of chunks) { all.set(c, off); off += c.byteLength }
  return new TextDecoder('utf-8', { fatal: false }).decode(all)
}

/** GET with SSRF checks on every hop, manual redirects (max 3), a 10 s timeout, a 1.5 MB cap and a content-type allow-list. */
export async function safeFetch(startUrl: string, deps: Deps): Promise<Fetched> {
  let url = startUrl
  for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
    let u: URL
    try { u = assertPublicHttpsUrl(url) } catch (e) { throw new RetrievalError((e as Error).message) }
    const addrs = await deps.resolve(u.hostname).catch(() => [] as string[])
    if (addrs.length === 0) throw new RetrievalError('The host name could not be looked up.')
    if (addrs.some(isNonPublicIp)) throw new RetrievalError('The host name does not point to a public address.')
    let res: Response
    try {
      res = await deps.fetch(u.toString(), {
        method: 'GET', redirect: 'manual', signal: AbortSignal.timeout(TIMEOUT_MS),
        headers: { 'User-Agent': 'DruthionATS-JobRetriever/1.0', Accept: 'application/rss+xml, application/atom+xml, application/xml, text/xml, text/html;q=0.9, application/xhtml+xml;q=0.9' },
      })
    } catch {
      throw new RetrievalError('The page could not be reached.')
    }
    if (res.status >= 300 && res.status < 400) {
      const loc = res.headers.get('location')
      if (!loc || hop === MAX_REDIRECTS) throw new RetrievalError('The page redirected too many times.')
      try { url = new URL(loc, u).toString() } catch { throw new RetrievalError('The page redirected to an invalid address.') }
      continue
    }
    if (res.status === 401 || res.status === 403) throw new RetrievalError('The site refused the request (it may not allow automated reading).')
    if (res.status === 404 || res.status === 410) throw new RetrievalError('The page was not found.')
    if (res.status === 429) throw new RetrievalError('The site asked us to slow down. Try again later.')
    if (!res.ok) throw new RetrievalError(`The site answered with an error (${res.status}).`)
    const contentType = res.headers.get('content-type') ?? ''
    if (!ALLOWED_TYPES.test(contentType)) throw new RetrievalError('The page is not a feed or a web page.')
    return { finalUrl: u.toString(), contentType, text: await readCapped(res) }
  }
  throw new RetrievalError('The page redirected too many times.')
}
