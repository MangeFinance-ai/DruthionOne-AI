// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { CALLER, ENV, authorization, fake, post, type Fake, type Script } from '../_test-support/fake-supabase'

const mocked = vi.hoisted(() => ({ createClient: (() => undefined) as unknown as Fake['createClient'] }))
vi.mock('https://esm.sh/@supabase/supabase-js@2.57.4', () => ({ createClient: (...a: Parameters<Fake['createClient']>) => mocked.createClient(...a) }))

const RSS = `<rss><channel><item><title>Java Dev</title><link>https://jobs.alpha.test/1</link><author>rec@alpha.test (Alpha Staffing)</author><description>Call 214-555-0100</description></item></channel></rss>`
const A = { id: 'a0000000-0000-4000-8000-000000000001', label: 'Alpha', url: 'https://jobs.alpha.test/feed.xml' }
const B = { id: 'b0000000-0000-4000-8000-000000000002', label: 'Beta', url: 'https://careers.beta.test/' }

type Net = Record<string, { ips?: string[]; res?: () => Response }>
async function run(script: Script, net: Net = {}, req: Request = post({})) {
  const f: Fake = fake(script)
  mocked.createClient = f.createClient
  const fetched: string[] = []
  vi.stubGlobal('fetch', vi.fn(async (url: string) => { fetched.push(url); return (net[new URL(url).hostname]?.res ?? (() => new Response(RSS, { status: 200, headers: { 'content-type': 'application/rss+xml' } })))() }))
  let handler: ((r: Request) => Promise<Response>) | undefined
  vi.stubGlobal('Deno', {
    serve: (h: typeof handler) => { handler = h }, env: { get: (k: string) => ENV[k] },
    resolveDns: async (host: string, type: string) => (type === 'A' ? net[host]?.ips ?? ['93.184.216.34'] : []),
  })
  vi.resetModules()
  await import('./index')
  const res = await handler!(req)
  return { f, res, fetched, text: await res.text() }
}
const stageOk = (p: unknown) => ({ data: { inserted: (p as { p_jobs: unknown[] }).p_jobs.length, refreshed: 0, skipped: 0 } })
const PLAN = { 'auth.getUser': CALLER, 'rpc:fn_retrieval_plan': { data: { sources: [A], active_sources: 1 } }, 'rpc:fn_stage_retrieved_jobs': stageOk }

describe('retrieve-jobs', () => {
  beforeEach(() => { vi.unstubAllGlobals(); vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'log').mockImplementation(() => {}) })

  it('refuses a request with no Authorization header before creating any client', async () => {
    const { f, res } = await run(PLAN, {}, post({}, {}))
    expect(res.status).toBe(401)
    expect(f.calls).toEqual([])
  })
  it('refuses a session that must change its password before any command', async () => {
    const { f, res, fetched } = await run(PLAN, {}, post({}, { Authorization: authorization(true) }))
    expect(res.status).toBe(403)
    expect(f.calls.filter((c) => c.includes('rpc:'))).toEqual([])
    expect(fetched).toEqual([])
  })
  it('a caller without ATS_OPENING CREATE (42501 from the plan) gets 403 and nothing is fetched or staged', async () => {
    const { f, res, fetched } = await run({ ...PLAN, 'rpc:fn_retrieval_plan': { error: { message: 'Not permitted.', code: '42501' } as never } })
    expect(res.status).toBe(403)
    expect(fetched).toEqual([])
    expect(f.calls.some((c) => c.includes('fn_stage_retrieved_jobs'))).toBe(false)
  })
  it('any other plan failure is a 503 with no database text', async () => {
    const { res, text } = await run({ ...PLAN, 'rpc:fn_retrieval_plan': { error: { message: 'relation ats.job_source does not exist', code: '42P01' } as never } })
    expect(res.status).toBe(503)
    expect(text).not.toContain('job_source')
  })
  it('holds no service-role client at all; every command runs on the caller session, in the ats schema', async () => {
    const { f, res } = await run(PLAN)
    expect(res.status).toBe(200)
    expect(f.clientCalls('admin')).toEqual([])
    expect(f.clientCalls('caller')).toEqual(['caller:auth.getUser', 'caller:rpc:fn_retrieval_plan', 'caller:rpc:fn_stage_retrieved_jobs'])
    expect(f.schemas).toEqual({ fn_retrieval_plan: 'ats', fn_stage_retrieved_jobs: 'ats' })
  })
  it('ignores the request body: no organization, url or job in it changes what is fetched or staged', async () => {
    const { f, fetched } = await run(PLAN, {}, post({ organization_id: 2, url: 'https://evil.test/', sources: [{ id: 'x', url: 'https://evil.test/' }], jobs: [{ title: 'Injected' }] }))
    expect(f.payloads['caller:rpc:fn_retrieval_plan']).toBeUndefined()
    expect(fetched).toEqual([A.url])
    expect(JSON.stringify(f.payloads['caller:rpc:fn_stage_retrieved_jobs'])).not.toContain('Injected')
  })
  it('fetches the planned source and stages its jobs with the vendor details, reporting counts only', async () => {
    const { f, res, text } = await run(PLAN)
    const staged = f.payloads['caller:rpc:fn_stage_retrieved_jobs'] as { p_source_id: string; p_jobs: Record<string, unknown>[]; p_error: string | null }
    expect(staged.p_source_id).toBe(A.id)
    expect(staged.p_error).toBeNull()
    expect(staged.p_jobs).toEqual([expect.objectContaining({ title: 'Java Dev', vendor_name: 'Alpha Staffing', vendor_email: 'rec@alpha.test', vendor_phone: '214-555-0100' })])
    const body = JSON.parse(text)
    expect(body).toMatchObject({ claimed: 1, active_sources: 1, results: [{ source_id: A.id, label: 'Alpha', ok: true, inserted: 1, refreshed: 0, skipped: 0, error: null }] })
    expect(res.status).toBe(200)
    expect(text).not.toContain('rec@alpha.test')                       // contact details are staged, never echoed
    expect(text).not.toContain('Java Dev')
  })
  it('a source that resolves to a private address is not fetched; it is recorded as an error and the next source still runs', async () => {
    const { f, fetched, text } = await run({ ...PLAN, 'rpc:fn_retrieval_plan': { data: { sources: [A, B], active_sources: 2 } } }, { 'jobs.alpha.test': { ips: ['10.0.0.7'] } })
    expect(fetched).toEqual([B.url])
    const stage = f.calls.filter((c) => c === 'caller:rpc:fn_stage_retrieved_jobs')
    expect(stage).toHaveLength(2)
    const body = JSON.parse(text)
    expect(body.results[0]).toMatchObject({ source_id: A.id, ok: false, error: 'The host name does not point to a public address.' })
    expect(body.results[1]).toMatchObject({ source_id: B.id, ok: true })
  })
  it('a page with nothing readable is recorded on the source with a fixed sentence (an empty list is staged)', async () => {
    const { f, text } = await run(PLAN, { 'jobs.alpha.test': { res: () => new Response('<html><body>hi</body></html>', { status: 200, headers: { 'content-type': 'text/html' } }) } })
    expect(f.payloads['caller:rpc:fn_stage_retrieved_jobs']).toEqual({ p_source_id: A.id, p_jobs: [], p_error: 'The page has no feed items or job posting data we can read.' })
    expect(JSON.parse(text).results[0].ok).toBe(false)
  })
  it('a staging failure is a fixed sentence (queue full is named), never database text', async () => {
    const full = await run({ ...PLAN, 'rpc:fn_stage_retrieved_jobs': { error: { message: 'The retrieved queue is full; dismiss some jobs first.', code: '55000' } as never } })
    expect(JSON.parse(full.text).results[0]).toMatchObject({ ok: false, error: 'The retrieved queue is full; dismiss some jobs first.' })
    const other = await run({ ...PLAN, 'rpc:fn_stage_retrieved_jobs': { error: { message: 'duplicate key value violates unique constraint "x"', code: '23505' } as never } })
    expect(JSON.parse(other.text).results[0].error).toBe('The jobs were read but could not be saved.')
    expect(other.text).not.toContain('unique constraint')
  })
  it('nothing to do (every source ran in the last minute) is a 200 with zero claimed', async () => {
    const { res, text, fetched } = await run({ ...PLAN, 'rpc:fn_retrieval_plan': { data: { sources: [], active_sources: 3 } } })
    expect(res.status).toBe(200)
    expect(JSON.parse(text)).toMatchObject({ claimed: 0, active_sources: 3, results: [] })
    expect(fetched).toEqual([])
  })
  it('answers OPTIONS for CORS and refuses other methods', async () => {
    expect((await run(PLAN, {}, new Request('https://functions.test/fn', { method: 'OPTIONS' }))).res.status).toBe(200)
    expect((await run(PLAN, {}, new Request('https://functions.test/fn', { method: 'GET' }))).res.status).toBe(405)
  })
})
