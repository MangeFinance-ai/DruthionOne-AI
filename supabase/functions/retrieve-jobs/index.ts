// "Retrieve jobs" for Druthion ATS: fetches the organization's job sources (career pages / RSS or Atom feeds) and stages what they say in the
// temporary queue (ats.retrieved_job), with the vendor name, phone and email the posting itself contains.
//
// ⚠️ THIS FUNCTION HOLDS NO SERVICE-ROLE KEY. Everything it writes goes through two security-definer commands called on the CALLER'S OWN session
//    (ats.fn_retrieval_plan, ats.fn_stage_retrieved_jobs, migration 100), which recheck the session, the active organization and ATS_OPENING CREATE.
//    A crafted request cannot name an organization, a source URL or a job: the body is ignored. The sources come from the database, for the
//    caller's own organization, and the same command rate-limits them (a source is claimed for 60 s) and caps what is staged.
// ⚠️ Fetching is SSRF-guarded (fetch-guard.ts / safe-fetch.ts): https only, public hosts only, redirects re-checked, 10 s, 1.5 MB.
// ⚠️ Fetched content never leaves this function except as staged job fields. The response and the logs carry counts and fixed sentences only --
//    never page text, never a vendor's phone or email. A failed source is recorded on the source (last_status ERROR + a fixed sentence) and the run
//    continues with the next one.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.57.4'
import { mustChangePassword, PASSWORD_CHANGE_REQUIRED } from '../_shared/session-guard.ts'
import { parseJobs } from './parse.ts'
import { RetrievalError, safeFetch, type Deps } from './safe-fetch.ts'

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } })

const MSG = {
  session: 'Your session is not valid. Sign in again.',
  forbidden: 'You do not have permission to retrieve jobs.',
  unavailable: 'Job retrieval is not available right now. Please try again later.',
  nothing: 'The page has no feed items or job posting data we can read.',
  stageFailed: 'The jobs were read but could not be saved.',
  queueFull: 'The retrieved queue is full; dismiss some jobs first.',
}
const RUN_BUDGET_MS = 45_000

type Source = { id: string; label: string; url: string }
type Result = { source_id: string; label: string; ok: boolean; inserted: number; refreshed: number; skipped: number; error: string | null }

function log(correlationId: string, stage: string, detail: Record<string, unknown>) {
  (stage === 'done' ? console.log : console.error)(JSON.stringify({ fn: 'retrieve-jobs', correlationId, stage, ...detail }))
}

const realDeps = (): Deps => ({
  fetch: (url, init) => fetch(url, init),
  resolve: async (host) => {
    const [a, aaaa] = await Promise.all([Deno.resolveDns(host, 'A').catch(() => [] as string[]), Deno.resolveDns(host, 'AAAA').catch(() => [] as string[])])
    return [...a, ...aaaa]
  },
})

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors })
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405)
  const auth = req.headers.get('Authorization')
  if (!auth) return json({ error: 'Missing Authorization header' }, 401)
  const correlationId = crypto.randomUUID()

  const caller = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: auth } } })
  const identity = await caller.auth.getUser()
  if (!identity.data.user) return json({ error: MSG.session }, 401)
  if (mustChangePassword(identity.data.user, auth)) return json({ error: PASSWORD_CHANGE_REQUIRED }, 403)

  const ats = caller.schema('ats')
  const plan = await ats.rpc('fn_retrieval_plan')
  if (plan.error) {
    if ((plan.error as { code?: string }).code === '42501') return json({ error: MSG.forbidden }, 403)
    log(correlationId, 'plan', { code: (plan.error as { code?: string }).code ?? null })
    return json({ error: MSG.unavailable, correlation_id: correlationId }, 503)
  }
  const sources = ((plan.data as { sources?: Source[] } | null)?.sources ?? []) as Source[]
  const active = Number((plan.data as { active_sources?: number } | null)?.active_sources ?? 0)

  const deps = realDeps()
  const started = Date.now()
  const results: Result[] = []
  for (const s of sources) {
    let jobs: ReturnType<typeof parseJobs>['jobs'] = []
    let error: string | null = null
    if (Date.now() - started > RUN_BUDGET_MS) error = 'Skipped: the run took too long. Try again.'
    else {
      try {
        const page = await safeFetch(s.url, deps)
        const parsed = parseJobs(page.text, page.contentType, page.finalUrl)
        jobs = parsed.jobs
        if (parsed.kind === 'none') error = MSG.nothing
      } catch (e) {
        error = e instanceof RetrievalError ? e.message : MSG.unavailable
        if (!(e instanceof RetrievalError)) log(correlationId, 'fetch', { source: s.id })
      }
    }
    const staged = await ats.rpc('fn_stage_retrieved_jobs', { p_source_id: s.id, p_jobs: jobs, p_error: error })
    if (staged.error) {
      const code = (staged.error as { code?: string }).code
      log(correlationId, 'stage', { source: s.id, code: code ?? null })
      results.push({ source_id: s.id, label: s.label, ok: false, inserted: 0, refreshed: 0, skipped: 0, error: code === '55000' ? MSG.queueFull : MSG.stageFailed })
      continue
    }
    const r = staged.data as { inserted: number; refreshed: number; skipped: number }
    results.push({ source_id: s.id, label: s.label, ok: error === null, inserted: r.inserted, refreshed: r.refreshed, skipped: r.skipped, error })
  }
  log(correlationId, 'done', { claimed: sources.length, active, ok: results.filter((r) => r.ok).length })
  return json({ claimed: sources.length, active_sources: active, results, correlation_id: correlationId })
})
