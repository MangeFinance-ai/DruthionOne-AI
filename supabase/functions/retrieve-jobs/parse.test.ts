// @vitest-environment node
import { describe, expect, it } from 'vitest'
import { MAX_JOBS, contactFrom, parseJobs, toText } from './parse'

const BASE = 'https://jobs.example.com/feed.xml'

describe('toText', () => {
  it('strips tags and scripts, decodes entities (also escaped HTML and CDATA), keeps line breaks', () => {
    expect(toText('<![CDATA[<p>Java &amp; Spring</p><script>alert(1)</script><p>Dallas</p>]]>')).toBe('Java & Spring\nDallas')
    expect(toText('&lt;b&gt;Bold&lt;/b&gt; &#65;&#x42; &nbsp;done')).toBe('Bold AB done')
  })
})

describe('contactFrom', () => {
  it('prefers mailto: / tel: links, then plain text; ignores no-reply addresses; rejects odd phone text', () => {
    expect(contactFrom('<a href="mailto:Rec@Vendor.com">mail</a> call <a href="tel:+1-214-555-0100">x</a>')).toEqual({ email: 'rec@vendor.com', phone: '+1-214-555-0100' })
    expect(contactFrom('Email noreply@x.com or hr@x.com. Phone (214) 555-0199 ext 12')).toEqual({ email: 'hr@x.com', phone: '(214) 555-0199 x12' })
    expect(contactFrom('Pay 120 000 per year, ref 2026-11-10')).toEqual({ email: null, phone: null })
  })
})

describe('RSS and Atom', () => {
  const rss = `<?xml version="1.0"?><rss><channel><title>Alpha</title>
    <item><title>Senior Java Developer</title><link>https://jobs.example.com/j/1</link><guid>g1</guid><pubDate>Tue, 10 Nov 2026 09:00:00 GMT</pubDate>
      <author>recruiter@alpha.test (Alpha Staffing)</author><location>Dallas, TX</location>
      <description><![CDATA[<p>Great role. Contact <a href="mailto:jobs@alpha.test">us</a> on 214-555-0100.</p>]]></description></item>
    <item><title>No link here</title><guid>only-guid</guid><description>x</description></item>
    <item><link>https://jobs.example.com/j/3</link></item>
    <item><title>HTTP only</title><link>http://jobs.example.com/j/4</link><guid>g4</guid></item>
    <item><title>HTTP and no guid</title><link>http://jobs.example.com/j/5</link></item>
  </channel></rss>`
  it('reads items, the vendor from the author, contact details from the description, and never guesses', () => {
    const p = parseJobs(rss, 'application/rss+xml', BASE)
    expect(p.kind).toBe('feed')
    expect(p.jobs).toHaveLength(3)                                      // no title, and an http-only link with no guid (no usable key), are skipped
    expect(p.jobs[0]).toMatchObject({
      external_key: 'https://jobs.example.com/j/1', title: 'Senior Java Developer', location: 'Dallas, TX', source_url: 'https://jobs.example.com/j/1',
      vendor_name: 'Alpha Staffing', vendor_email: 'recruiter@alpha.test', vendor_phone: '214-555-0100', posted_at: '2026-11-10T09:00:00.000Z',
    })
    expect(p.jobs[0].description).toBe('Great role. Contact us on 214-555-0100.')
    expect(p.jobs[1]).toMatchObject({ external_key: 'only-guid', source_url: null, vendor_name: null, vendor_email: null, vendor_phone: null, posted_at: null })
    expect(p.jobs[2]).toMatchObject({ title: 'HTTP only', external_key: 'g4', source_url: null })
  })
  it('reads Atom entries (link href, author name, summary)', () => {
    const atom = `<feed xmlns="http://www.w3.org/2005/Atom"><entry><title>QA Engineer</title><id>urn:1</id><link href="/j/9" rel="alternate"/><updated>2026-11-01T00:00:00Z</updated>
      <author><name>Beta Consulting</name></author><summary>Reach hr@beta.test</summary></entry></feed>`
    const p = parseJobs(atom, 'application/atom+xml', 'https://jobs.example.com/atom')
    expect(p.jobs).toEqual([expect.objectContaining({ external_key: 'https://jobs.example.com/j/9', title: 'QA Engineer', vendor_name: 'Beta Consulting', vendor_email: 'hr@beta.test', posted_at: '2026-11-01T00:00:00.000Z' })])
  })
  it('caps a long feed at MAX_JOBS', () => {
    const items = Array.from({ length: 150 }, (_, i) => `<item><title>Job ${i}</title><link>https://jobs.example.com/j/${i}</link></item>`).join('')
    expect(parseJobs(`<rss><channel>${items}</channel></rss>`, 'text/xml', BASE).jobs).toHaveLength(MAX_JOBS)
  })
})

describe('schema.org JobPosting JSON-LD', () => {
  const page = (...blocks: string[]) => `<html><head>${blocks.map((b) => `<script type="application/ld+json">${b}</script>`).join('')}</head><body><script>var x = 1</script></body></html>`
  const posting = {
    '@context': 'https://schema.org', '@type': 'JobPosting', title: 'Data Engineer', url: 'https://careers.example.com/p/42', datePosted: '2026-11-12',
    description: '<p>Build pipelines.</p><p>Questions: <a href="mailto:talent@gamma.test">talent@gamma.test</a></p>',
    hiringOrganization: { '@type': 'Organization', name: 'Gamma Tech', telephone: '+1 469 555 0142', email: 'ops@gamma.test' },
    jobLocation: { '@type': 'Place', address: { addressLocality: 'Plano', addressRegion: 'TX', addressCountry: 'US' } },
  }
  it('reads the posting, the organization contact and the location', () => {
    const p = parseJobs(page(JSON.stringify(posting)), 'text/html', 'https://careers.example.com/')
    expect(p.kind).toBe('jsonld')
    expect(p.jobs).toEqual([{
      external_key: 'https://careers.example.com/p/42', title: 'Data Engineer', location: 'Plano, TX, US', description: 'Build pipelines.\nQuestions: talent@gamma.test',
      posted_at: '2026-11-12T00:00:00.000Z', source_url: 'https://careers.example.com/p/42', vendor_name: 'Gamma Tech', vendor_phone: '+1 469 555 0142', vendor_email: 'ops@gamma.test',
    }])
  })
  it('finds postings in @graph, in arrays and under an @type array; skips a broken block and keeps the others', () => {
    const html = page('{ this is not json', JSON.stringify({ '@graph': [{ '@type': 'WebSite' }, { ...posting, '@type': ['Thing', 'JobPosting'], title: 'In graph', url: 'https://careers.example.com/p/1' }] }),
      JSON.stringify([{ ...posting, title: 'In array', url: 'https://careers.example.com/p/2' }]))
    expect(parseJobs(html, 'text/html', 'https://careers.example.com/').jobs.map((j) => j.title)).toEqual(['In graph', 'In array'])
  })
  it('does not invent a vendor: no hiringOrganization means no vendor name; contact falls back to the description only', () => {
    const bare: Record<string, unknown> = { ...posting }
    delete bare.hiringOrganization
    const p = parseJobs(page(JSON.stringify(bare)), 'text/html', 'https://careers.example.com/')
    expect(p.jobs[0]).toMatchObject({ vendor_name: null, vendor_email: 'talent@gamma.test', vendor_phone: null })
  })
  it('resolves a relative url, drops an http one (key falls back to page + identifier), marks remote work', () => {
    const rel = parseJobs(page(JSON.stringify({ ...posting, url: '/p/7' })), 'text/html', 'https://careers.example.com/jobs').jobs[0]
    expect(rel.source_url).toBe('https://careers.example.com/p/7')
    const http = parseJobs(page(JSON.stringify({ ...posting, url: 'http://careers.example.com/p/8', identifier: { '@type': 'PropertyValue', value: 'REQ-8' }, jobLocation: undefined, jobLocationType: 'TELECOMMUTE' })), 'text/html', 'https://careers.example.com/jobs').jobs[0]
    expect(http).toMatchObject({ source_url: null, external_key: 'https://careers.example.com/jobs#REQ-8', location: 'Remote' })
  })
  it('rejects a bad contact in JSON-LD instead of storing it', () => {
    const j = parseJobs(page(JSON.stringify({ ...posting, hiringOrganization: { name: 'Gamma', telephone: 'call us', email: 'noreply@gamma.test' }, description: 'none' })), 'text/html', 'https://careers.example.com/').jobs[0]
    expect(j).toMatchObject({ vendor_name: 'Gamma', vendor_phone: null, vendor_email: null })
  })
  it('a page with no postings is kind none', () => {
    expect(parseJobs('<html><body>Careers</body></html>', 'text/html', 'https://careers.example.com/')).toEqual({ kind: 'none', jobs: [] })
    expect(parseJobs('<rss><channel></channel></rss>', 'application/rss+xml', BASE)).toEqual({ kind: 'none', jobs: [] })
  })
})
