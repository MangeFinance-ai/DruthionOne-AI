// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { ENV, fake, loadHandler, type Fake, type Script } from '../_test-support/fake-supabase'

const mocked = vi.hoisted(() => ({ createClient: (() => undefined) as unknown as Fake['createClient'] }))
vi.mock('https://esm.sh/@supabase/supabase-js@2.57.4', () => ({ createClient: (...a: Parameters<Fake['createClient']>) => mocked.createClient(...a) }))

const EXTRA_ENV: Record<string, string> = {
  GOOGLE_OAUTH_CLIENT_ID: 'client-id', GOOGLE_OAUTH_CLIENT_SECRET: 'client-secret',
  MICROSOFT_OAUTH_CLIENT_ID: 'ms-client-id', MICROSOFT_OAUTH_CLIENT_SECRET: 'ms-client-secret',
  INTEGRATIONS_ALLOWED_ORIGINS: 'http://localhost:5174',
}
const PENDING = { organization_id: 178, provider_code: 'GOOGLE', auth_user_id: '11111111-1111-1111-1111-111111111111', code_verifier: 'v'.repeat(43), return_origin: 'http://localhost:5174' }
const TAKEN: Script = { 'rpc:fn_integration_oauth_take': { data: PENDING, error: null } }

let googleCalls: { url: string; body: string }[] = []
function google(reply: (url: string) => { status: number; body?: unknown } | Error) {
  googleCalls = []
  vi.stubGlobal('fetch', async (url: string, init?: RequestInit) => {
    googleCalls.push({ url: String(url), body: String(init?.body ?? '') })
    const r = reply(String(url))
    if (r instanceof Error) throw r
    return new Response(r.body === undefined ? null : JSON.stringify(r.body), { status: r.status })
  })
}
const goodGoogle = (url: string) =>
  url.includes('/token') ? { status: 200, body: { access_token: 'ya29.access', refresh_token: '1//refresh' } }
    : url.includes('userinfo') ? { status: 200, body: { email: 'ops@acme.test' } }
      : new Error(`unexpected ${url}`)

async function run(script: Script, query: string, method = 'GET') {
  const f: Fake = fake(script)
  mocked.createClient = f.createClient
  const fetchStub = globalThis.fetch
  const handler = await loadHandler(() => import('./index'))
  vi.stubGlobal('fetch', fetchStub)
  const res = await handler(new Request(`https://project.supabase.test/functions/v1/integration-oauth-callback${query}`, { method }))
  return { f, res, text: await res.text(), location: res.headers.get('Location') }
}

beforeEach(() => { Object.assign(ENV, EXTRA_ENV); google(() => new Error('no Google call was expected')) })
afterEach(() => { for (const k of Object.keys(EXTRA_ENV)) delete ENV[k]; vi.unstubAllGlobals() })

describe('integration-oauth-callback', () => {
  it('takes the state by its hash, exchanges the code with the PKCE verifier, stores the refresh token and returns to the app', async () => {
    google(goodGoogle)
    const { f, res, location } = await run(TAKEN, '?state=the-state&code=auth-code')
    expect(res.status).toBe(302)
    expect(location).toBe('http://localhost:5174/admin/integrations?integration=google&result=connected')
    expect(res.headers.get('Referrer-Policy')).toBe('no-referrer')

    const taken = f.payloads['admin:rpc:fn_integration_oauth_take'] as { p_state_hash: string }
    expect(taken.p_state_hash).toMatch(/^[0-9a-f]{64}$/)
    expect(taken.p_state_hash).not.toBe('the-state')

    const exchange = new URLSearchParams(googleCalls[0].body)
    expect(googleCalls[0].url).toBe('https://oauth2.googleapis.com/token')
    expect(exchange.get('code')).toBe('auth-code')
    expect(exchange.get('code_verifier')).toBe(PENDING.code_verifier)
    expect(exchange.get('redirect_uri')).toBe('https://project.supabase.test/functions/v1/integration-oauth-callback')

    expect(f.payloads['admin:rpc:fn_integration_store']).toEqual({
      p_organization_id: 178, p_provider_code: 'GOOGLE',
      p_config: { account_email: 'ops@acme.test', scopes: ['openid', 'email', 'profile'] },
      p_secret: '1//refresh', p_secret_hint: null, p_connected_by: PENDING.auth_user_id,
      p_check_ok: true, p_check_message: 'Connected to the Google account ops@acme.test.',
    })
    // The service role is the only client: there is no user token on this request.
    expect(f.clientCalls('caller')).toEqual([])
  })

  it.each(['', '?code=auth-code', `?state=${'x'.repeat(201)}`])('refuses a request with no usable state (%s) without touching the database', async (query) => {
    const { f, res, location } = await run(TAKEN, query)
    expect(res.status).toBe(400)
    expect(location).toBeNull()
    expect(f.calls).toEqual([])
  })

  it('a used, expired or unknown state gets a page, not a redirect anywhere', async () => {
    const { f, res, location, text } = await run({ 'rpc:fn_integration_oauth_take': { data: null, error: null } }, '?state=replayed&code=auth-code')
    expect(res.status).toBe(400)
    expect(location).toBeNull()
    expect(text).toContain('has expired or was already used')
    expect(f.calls).not.toContain('admin:rpc:fn_integration_store')
    expect(googleCalls).toEqual([])
  })

  it('never redirects to an origin that is no longer allowed', async () => {
    const { res, location } = await run({ 'rpc:fn_integration_oauth_take': { data: { ...PENDING, return_origin: 'https://removed.example' }, error: null } }, '?state=s&code=c')
    expect(res.status).toBe(400)
    expect(location).toBeNull()
  })

  it('the administrator pressing Cancel at Google stores nothing', async () => {
    const { f, location } = await run(TAKEN, '?state=s&error=access_denied')
    expect(location).toBe('http://localhost:5174/admin/integrations?integration=google&result=cancelled')
    expect(f.calls).not.toContain('admin:rpc:fn_integration_store')
  })

  it.each([
    ['Google refuses the code', (url: string) => (url.includes('/token') ? { status: 400, body: { error: 'invalid_grant' } } : { status: 200, body: {} })],
    ['Google returns no refresh token', (url: string) => (url.includes('/token') ? { status: 200, body: { access_token: 'ya29' } } : { status: 200, body: {} })],
    ['Google cannot be reached', () => new TypeError('network down')],
  ])('%s: back to the app with an error, nothing stored', async (_, reply) => {
    google(reply as (url: string) => { status: number; body?: unknown } | Error)
    const { f, location } = await run(TAKEN, '?state=s&code=c')
    expect(location).toBe('http://localhost:5174/admin/integrations?integration=google&result=error')
    expect(f.calls).not.toContain('admin:rpc:fn_integration_store')
  })

  it('refuses anything but GET', async () => {
    const { res } = await run(TAKEN, '?state=s&code=c', 'POST')
    expect(res.status).toBe(405)
  })
})

describe('integration-oauth-callback: Outlook', () => {
  const OUTLOOK: Script = { 'rpc:fn_integration_oauth_take': { data: { ...PENDING, provider_code: 'OUTLOOK' }, error: null } }
  const goodMicrosoft = (url: string) =>
    url.includes('/oauth2/v2.0/token') ? { status: 200, body: { access_token: 'eyJ.access', refresh_token: 'M.refresh' } }
      : url.startsWith('https://graph.microsoft.com/v1.0/me') ? { status: 200, body: { mail: null, userPrincipalName: 'ops@acme.onmicrosoft.com' } }
        : new Error(`unexpected ${url}`)

  it('the stored provider decides: exchanges with Microsoft, reads the address from Graph, stores under OUTLOOK', async () => {
    google(goodMicrosoft)
    const { f, location } = await run(OUTLOOK, '?state=s&code=ms-code')
    expect(location).toBe('http://localhost:5174/admin/integrations?integration=outlook&result=connected')
    expect(googleCalls[0].url).toBe('https://login.microsoftonline.com/common/oauth2/v2.0/token')
    const exchange = new URLSearchParams(googleCalls[0].body)
    expect(exchange.get('code_verifier')).toBe(PENDING.code_verifier)
    expect(exchange.get('scope')).toBe('openid email profile offline_access User.Read')
    expect(f.payloads['admin:rpc:fn_integration_store']).toMatchObject({
      p_provider_code: 'OUTLOOK', p_secret: 'M.refresh',
      p_config: { account_email: 'ops@acme.onmicrosoft.com', scopes: ['openid', 'email', 'profile', 'offline_access', 'User.Read'] },
      p_check_message: 'Connected to the Microsoft account ops@acme.onmicrosoft.com.',
    })
  })

  it('Cancel at Microsoft comes back as outlook/cancelled and stores nothing', async () => {
    const { f, location } = await run(OUTLOOK, '?state=s&error=access_denied&error_description=user+cancelled')
    expect(location).toBe('http://localhost:5174/admin/integrations?integration=outlook&result=cancelled')
    expect(f.calls).not.toContain('admin:rpc:fn_integration_store')
  })

  it('a stored state for an unknown provider is refused with a page', async () => {
    const { res, location } = await run({ 'rpc:fn_integration_oauth_take': { data: { ...PENDING, provider_code: 'STRIPE' }, error: null } }, '?state=s&code=c')
    expect(res.status).toBe(400)
    expect(location).toBeNull()
  })
})
