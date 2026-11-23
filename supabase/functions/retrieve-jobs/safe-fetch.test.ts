// @vitest-environment node
import { describe, expect, it, vi } from 'vitest'
import { MAX_BYTES, RetrievalError, safeFetch, type Deps } from './safe-fetch'

const ok = (body: string, type = 'application/rss+xml') => new Response(body, { status: 200, headers: { 'content-type': type } })
const redirect = (to: string) => new Response(null, { status: 302, headers: { location: to } })
const deps = (responses: Response[], resolve: Deps['resolve'] = async () => ['93.184.216.34']) => {
  const f = vi.fn(async () => responses.shift()!)
  return { f, d: { fetch: f as unknown as Deps['fetch'], resolve } satisfies Deps }
}

describe('safeFetch', () => {
  it('returns the body, asks for it with a manual redirect policy, a timeout and a user agent', async () => {
    const { f, d } = deps([ok('<rss/>')])
    const r = await safeFetch('https://jobs.example.com/feed.xml', d)
    expect(r).toEqual({ finalUrl: 'https://jobs.example.com/feed.xml', contentType: 'application/rss+xml', text: '<rss/>' })
    const init = f.mock.calls[0][1] as RequestInit
    expect(init.redirect).toBe('manual')
    expect(init.signal).toBeInstanceOf(AbortSignal)
    expect((init.headers as Record<string, string>)['User-Agent']).toMatch(/DruthionATS/)
  })
  it('never fetches a host that resolves to a private address, or that does not resolve', async () => {
    for (const ips of [['10.0.0.5'], ['93.184.216.34', '169.254.169.254'], ['::1'], []]) {
      const { f, d } = deps([ok('x')], async () => ips)
      await expect(safeFetch('https://jobs.example.com/', d)).rejects.toBeInstanceOf(RetrievalError)
      expect(f).not.toHaveBeenCalled()
    }
  })
  it('never fetches a refused address (http, IP literal)', async () => {
    const { f, d } = deps([ok('x')])
    await expect(safeFetch('http://jobs.example.com/', d)).rejects.toThrow('https')
    await expect(safeFetch('https://169.254.169.254/latest/meta-data', d)).rejects.toThrow('IP addresses')
    expect(f).not.toHaveBeenCalled()
  })
  it('follows a redirect to another public host and re-checks it', async () => {
    const { f, d } = deps([redirect('https://careers.example.org/jobs'), ok('<rss/>')])
    const r = await safeFetch('https://jobs.example.com/', d)
    expect(r.finalUrl).toBe('https://careers.example.org/jobs')
    expect(f).toHaveBeenCalledTimes(2)
  })
  it('refuses a redirect to http, to an IP literal, or to a host that resolves privately -- without fetching it', async () => {
    for (const to of ['http://jobs.example.com/x', 'https://127.0.0.1/', 'https://evil.example.net/']) {
      const { f, d } = deps([redirect(to), ok('secret')], async (h) => (h === 'evil.example.net' ? ['10.0.0.9'] : ['93.184.216.34']))
      await expect(safeFetch('https://jobs.example.com/', d)).rejects.toBeInstanceOf(RetrievalError)
      expect(f).toHaveBeenCalledTimes(1)
    }
  })
  it('stops after three redirects', async () => {
    const { d } = deps([redirect('https://a.example.com/'), redirect('https://b.example.com/'), redirect('https://c.example.com/'), redirect('https://d.example.com/'), ok('x')])
    await expect(safeFetch('https://jobs.example.com/', d)).rejects.toThrow('redirected too many times')
  })
  it('refuses a body over the cap, whether declared or streamed, and a type that is not a feed or page', async () => {
    const declared = new Response('x', { status: 200, headers: { 'content-type': 'text/html', 'content-length': String(MAX_BYTES + 1) } })
    await expect(safeFetch('https://jobs.example.com/', deps([declared]).d)).rejects.toThrow('larger than')
    const chunk = new Uint8Array(500_000)
    let sent = 0
    const streamed = new Response(new ReadableStream({ pull(c) { if (sent++ < 5) c.enqueue(chunk); else c.close() } }), { status: 200, headers: { 'content-type': 'text/html' } })
    await expect(safeFetch('https://jobs.example.com/', deps([streamed]).d)).rejects.toThrow('larger than')
    await expect(safeFetch('https://jobs.example.com/', deps([ok('%PDF', 'application/pdf')]).d)).rejects.toThrow('not a feed or a web page')
  })
  it.each([[403, 'refused'], [404, 'not found'], [429, 'slow down'], [500, 'error (500)']])('status %s gives a fixed sentence', async (status, text) => {
    await expect(safeFetch('https://jobs.example.com/', deps([new Response('secret body', { status })]).d)).rejects.toThrow(text)
  })
  it('a network failure is a fixed sentence, not the provider error', async () => {
    const d: Deps = { fetch: async () => { throw new Error('connect ECONNREFUSED 10.1.2.3:443') }, resolve: async () => ['93.184.216.34'] }
    const err = await safeFetch('https://jobs.example.com/', d).catch((e: Error) => e)
    expect(err).toBeInstanceOf(RetrievalError)
    expect((err as Error).message).not.toContain('10.1.2.3')
  })
})
