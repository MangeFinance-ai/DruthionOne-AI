// Turns a fetched feed or career page into job rows. Reads ONLY what the document itself says: a value that is not there stays absent
// (the queue shows "not in the posting"); nothing is guessed, defaulted or filled from elsewhere.
//   * RSS / Atom: every <item> / <entry>.
//   * Any other page: its schema.org JobPosting JSON-LD blocks (the standard career pages publish for Google for Jobs).
// The vendor name, phone and email come from the posting: hiringOrganization (name, telephone, email) or contactPoint in JSON-LD, a
// company / author tag in a feed, then a mailto: / tel: link or a plain email / US-style phone number in the description text.
// Everything returned is plain text (tags stripped, entities decoded) and length-capped; the database trims and validates again.

export type RetrievedJob = {
  external_key: string; title: string; location: string | null; description: string | null; posted_at: string | null
  source_url: string | null; vendor_name: string | null; vendor_phone: string | null; vendor_email: string | null
}
export type Parsed = { kind: 'feed' | 'jsonld' | 'none'; jobs: RetrievedJob[] }
export const MAX_JOBS = 100

const NAMED: Record<string, string> = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ' }
export const decodeEntities = (s: string): string =>
  s.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, e: string) => {
    if (e[0] === '#') { const n = e[1].toLowerCase() === 'x' ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10); return n > 0 && n < 0x110000 ? String.fromCodePoint(n) : '' }
    return NAMED[e.toLowerCase()] ?? m
  })
const unCdata = (s: string) => s.replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, '$1')
/** Plain text from possibly escaped or CDATA-wrapped HTML. Block tags become line breaks. */
export function toText(raw: string | null | undefined): string {
  if (!raw) return ''
  let t = decodeEntities(unCdata(raw))
  t = t.replace(/<(script|style)[\s\S]*?<\/\1>/gi, ' ').replace(/<\s*(br|\/p|\/div|\/li|\/h[1-6]|\/tr)\s*\/?>/gi, '\n').replace(/<[^>]*>/g, ' ')
  return decodeEntities(t).replace(/[ \t\f\v ]+/g, ' ').replace(/ *\n */g, '\n').replace(/\n{3,}/g, '\n\n').trim()
}
const cap = (s: string | null | undefined, n: number): string | null => { const t = (s ?? '').trim(); return t ? t.slice(0, n) : null }

const EMAIL = /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/g
const PHONE = /(?:\+?1[\s.-]?)?\(?\d{3}\)?[\s.-]\d{3}[\s.-]\d{4}(?:\s?(?:x|ext\.?)\s?\d{1,6})?/
const NOISE = /(no-?reply|do-?not-?reply|donotreply|privacy@|unsubscribe)/i

/** First usable email and phone from a block of source text (HTML or plain): mailto: / tel: links first, then plain text. */
export function contactFrom(raw: string): { email: string | null; phone: string | null } {
  const html = decodeEntities(unCdata(raw))
  const mail = html.match(/mailto:([^"'?>\s]+)/i)?.[1]
  const tel = html.match(/tel:([+0-9().\-\sx]{7,30})/i)?.[1]
  const text = toText(raw)
  const email = [mail, ...(text.match(EMAIL) ?? [])].find((e) => e && !NOISE.test(e) && /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(e)) ?? null
  // "ext 12" / "ext. 12" become "x12": the database accepts only digits, + ( ) . - x and spaces in a phone.
  const phone = (tel ?? text.match(PHONE)?.[0] ?? '').replace(/\s*ext\.?\s*/i, ' x').trim()
  return { email: email ? email.toLowerCase() : null, phone: phone && /^[0-9+().x\s-]+$/.test(phone) ? phone : null }
}

// ---- RSS / Atom ---------------------------------------------------------------------------------------------------------------------
const esc = (s: string) => s.replace(/[.*+?^${}()|[\]\\:]/g, '\\$&')
const tagText = (block: string, name: string): string | null => block.match(new RegExp(`<${esc(name)}(?:\\s[^>]*)?>([\\s\\S]*?)</${esc(name)}>`, 'i'))?.[1] ?? null
const firstTag = (block: string, names: string[]): string | null => { for (const n of names) { const v = tagText(block, n); if (v && toText(v)) return v } return null }

function parseFeed(xml: string, baseUrl: string): RetrievedJob[] {
  const jobs: RetrievedJob[] = []
  for (const m of xml.matchAll(/<(item|entry)(?:\s[^>]*)?>([\s\S]*?)<\/\1>/gi)) {
    if (jobs.length >= MAX_JOBS) break
    const b = m[2]
    const title = cap(toText(tagText(b, 'title')), 200)
    if (!title) continue
    const linkAttr = b.match(/<link\b[^>]*\bhref\s*=\s*["']([^"']+)["']/i)?.[1]
    const link = https(toText(tagText(b, 'link')) || linkAttr || null, baseUrl)
    const guid = cap(toText(tagText(b, 'guid') ?? tagText(b, 'id')), 500)
    const key = link ?? guid
    if (!key) continue
    const body = firstTag(b, ['content:encoded', 'description', 'summary', 'content']) ?? ''
    const { email: bodyEmail, phone: bodyPhone } = contactFrom(body)
    // RSS <author> is "address (Name)"; Atom <author><name>. A company tag wins over both.
    const authorRaw = toText(tagText(b, 'author') ?? '')
    const authorEmail = authorRaw.match(EMAIL)?.[0] ?? null
    const authorName = authorRaw.match(/\(([^)]+)\)/)?.[1] ?? (authorEmail ? null : authorRaw) ?? null
    const vendor = cap(toText(firstTag(b, ['company', 'job:company', 'employer', 'dc:creator']) ?? tagText(tagText(b, 'author') ?? '', 'name') ?? authorName), 200)
    jobs.push({
      external_key: key, title, location: cap(toText(firstTag(b, ['location', 'job:location', 'joblocation', 'city'])), 200),
      description: cap(toText(body), 4000), posted_at: isoDate(toText(firstTag(b, ['pubDate', 'published', 'updated', 'dc:date']))),
      source_url: link, vendor_name: vendor, vendor_phone: cap(bodyPhone, 40), vendor_email: cap(authorEmail && !NOISE.test(authorEmail) ? authorEmail.toLowerCase() : bodyEmail, 254),
    })
  }
  return jobs
}

// ---- schema.org JobPosting JSON-LD --------------------------------------------------------------------------------------------------
type Json = Record<string, unknown>
const asArray = <T>(v: T | T[] | null | undefined): T[] => (v == null ? [] : Array.isArray(v) ? v : [v])
const str = (v: unknown): string => (typeof v === 'string' ? v : typeof v === 'number' ? String(v) : '')
function collectPostings(node: unknown, out: Json[], depth = 0): void {
  if (depth > 4 || node == null || typeof node !== 'object') return
  if (Array.isArray(node)) { for (const n of node) collectPostings(n, out, depth + 1); return }
  const o = node as Json
  if (asArray(o['@type'] as string | string[]).some((t) => str(t).toLowerCase() === 'jobposting')) out.push(o)
  for (const k of ['@graph', 'itemListElement', 'item', 'mainEntity']) if (o[k]) collectPostings(o[k], out, depth + 1)
}
function placeText(loc: unknown): string {
  const parts = asArray(loc as Json | Json[]).map((l) => {
    const a = (l && typeof l === 'object' ? (l as Json).address ?? l : null) as Json | string | null
    if (!a) return ''
    if (typeof a === 'string') return a
    const country = typeof a.addressCountry === 'object' && a.addressCountry ? str((a.addressCountry as Json).name) : str(a.addressCountry)
    return [str(a.addressLocality), str(a.addressRegion), country].filter(Boolean).join(', ')
  }).filter(Boolean)
  return parts.slice(0, 3).join(' | ')
}
function parseJsonLd(html: string, baseUrl: string): RetrievedJob[] {
  const nodes: Json[] = []
  for (const m of html.matchAll(/<script\b[^>]*type\s*=\s*["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi)) {
    try { collectPostings(JSON.parse(unCdata(m[1]).trim()), nodes) } catch { /* a broken block is skipped, the rest still count */ }
  }
  const jobs: RetrievedJob[] = []
  for (const n of nodes) {
    if (jobs.length >= MAX_JOBS) break
    const title = cap(toText(str(n.title) || str(n.name)), 200)
    if (!title) continue
    const org = (n.hiringOrganization && typeof n.hiringOrganization === 'object' ? n.hiringOrganization : {}) as Json
    const cp = asArray(org.contactPoint as Json | Json[])[0] ?? ({} as Json)
    const desc = str(n.description)
    const found = contactFrom(desc)
    const place = placeText(n.jobLocation) || (str(n.jobLocationType).toUpperCase() === 'TELECOMMUTE' ? 'Remote' : '')
    const url = https(str(n.url) || null, baseUrl)
    const idv = typeof n.identifier === 'object' && n.identifier ? str((n.identifier as Json).value) : str(n.identifier)
    const key = url ?? `${baseUrl}#${idv || `${title}|${place}`.toLowerCase().replace(/[^a-z0-9]+/g, '-').slice(0, 120)}`
    const email = str(org.email) || str((cp as Json).email) || found.email
    const phone = str(org.telephone) || str((cp as Json).telephone) || found.phone
    jobs.push({
      external_key: key.slice(0, 500), title, location: cap(place, 200), description: cap(toText(desc), 4000), posted_at: isoDate(str(n.datePosted)),
      source_url: url, vendor_name: cap(toText(str(org.name)), 200), vendor_phone: cap(phone && /^[0-9+().x\s-]+$/.test(phone.trim()) ? phone : null, 40),
      vendor_email: cap(email && /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email.trim()) && !NOISE.test(email) ? email.trim().toLowerCase() : null, 254),
    })
  }
  return jobs
}

function https(raw: string | null | undefined, base: string): string | null {
  if (!raw) return null
  try { const u = new URL(raw.trim(), base); return u.protocol === 'https:' ? u.toString().slice(0, 500) : null } catch { return null }
}
function isoDate(raw: string | null | undefined): string | null {
  if (!raw) return null
  const t = Date.parse(raw)
  return Number.isNaN(t) ? null : new Date(t).toISOString()
}

/** Feed when the document says so; otherwise the page's JobPosting data. `kind: 'none'` = nothing recognisable (the caller reports it). */
export function parseJobs(text: string, contentType: string, baseUrl: string): Parsed {
  const head = text.trimStart().slice(0, 300).toLowerCase()
  const isFeed = /(rss|atom)/i.test(contentType) || head.startsWith('<?xml') || head.startsWith('<rss') || head.startsWith('<feed') || (/xml/i.test(contentType) && !/html/i.test(contentType))
  if (isFeed) { const jobs = parseFeed(text, baseUrl); return { kind: jobs.length ? 'feed' : 'none', jobs } }
  const jobs = parseJsonLd(text, baseUrl)
  return { kind: jobs.length ? 'jsonld' : 'none', jobs }
}
