// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { authorization, CALLER, ENV, fake, loadHandler, post, type Fake, type Script } from '../_test-support/fake-supabase'

const mocked = vi.hoisted(() => ({ createClient: (() => undefined) as unknown as Fake['createClient'] }))
vi.mock('https://esm.sh/@supabase/supabase-js@2.57.4', () => ({ createClient: (...a: Parameters<Fake['createClient']>) => mocked.createClient(...a) }))

const ORG = 178
const STRIPE_KEY = 'sk_test_51AbCdEfGhIjKlMnOpQrStUv'
const MAPBOX_TOKEN = 'pk.eyJ1IjoiYWNtZSJ9.c2lnbmF0dXJl'
const ALLOWED: Script = { 'auth.getUser': CALLER, 'rpc:fn_has_interface_privilege_in_org': { data: true, error: null } }
const EXTRA_ENV: Record<string, string> = {
  GOOGLE_OAUTH_CLIENT_ID: 'client-id.apps.googleusercontent.com', GOOGLE_OAUTH_CLIENT_SECRET: 'client-secret',
  MICROSOFT_OAUTH_CLIENT_ID: 'ms-client-id', MICROSOFT_OAUTH_CLIENT_SECRET: 'ms-client-secret',
  INTEGRATIONS_ALLOWED_ORIGINS: 'http://localhost:5174, https://app.example.test',
}

type Reply = { status: number; body?: unknown }
let providerCalls: { url: string; init?: RequestInit }[] = []

function provider(reply: (url: string) => Reply | Error) {
  providerCalls = []
  vi.stubGlobal('fetch', async (url: string, init?: RequestInit) => {
    providerCalls.push({ url: String(url), init })
    const r = reply(String(url))
    if (r instanceof Error) throw r
    return new Response(r.body === undefined ? null : JSON.stringify(r.body), { status: r.status, headers: { 'Content-Type': 'application/json' } })
  })
}

async function run(script: Script, body: unknown, headers?: Record<string, string>) {
  const f: Fake = fake(script)
  mocked.createClient = f.createClient
  const handler = await loadHandler(() => import('./index'))
  vi.stubGlobal('fetch', globalThis.fetch)  // keep the provider stub loadHandler's Deno stub does not touch
  const res = await handler(headers ? post(body, headers) : post(body))
  const text = await res.text()
  return { f, res, text, json: (() => { try { return JSON.parse(text) } catch { return null } })() }
}

const connectStripe = { action: 'connect', organizationId: ORG, provider: 'STRIPE', credentials: { secretKey: STRIPE_KEY } }
const connectMapbox = { action: 'connect', organizationId: ORG, provider: 'MAPBOX', credentials: { publicToken: MAPBOX_TOKEN } }
const stripeAccount: Reply = { status: 200, body: { id: 'acct_123', business_profile: { name: 'Acme Ltd' } } }

beforeEach(() => {
  Object.assign(ENV, EXTRA_ENV)
  provider(() => new Error('no provider call was expected'))
})
afterEach(() => {
  for (const k of Object.keys(EXTRA_ENV)) delete ENV[k]
  vi.unstubAllGlobals()
})

describe('manage-integration: who may do what', () => {
  it('refuses a request with no Authorization header, before anything is built', async () => {
    const { f, res } = await run(ALLOWED, connectStripe, {})
    expect(res.status).toBe(401)
    expect(f.calls).toEqual([])
  })

  it('refuses a session that is not valid, and never builds the service-role client', async () => {
    const { f, res } = await run({ 'auth.getUser': { data: { user: null } } }, connectStripe)
    expect(res.status).toBe(401)
    expect(f.clientCalls('admin')).toEqual([])
    expect(providerCalls).toEqual([])
  })

  it('refuses a session that must change its temporary password', async () => {
    const { f, res } = await run(ALLOWED, connectStripe, { Authorization: authorization(true) })
    expect(res.status).toBe(403)
    expect(f.clientCalls('admin')).toEqual([])
  })

  it.each([
    ['a refusal', { data: false, error: null }],
    ['an error', { data: null, error: { message: 'boom' } }],
    ['anything but a literal true', { data: 'yes', error: null }],
  ])('treats %s from the privilege check as no: nothing is checked with the provider or stored', async (_, answer) => {
    const { f, res, json } = await run({ ...ALLOWED, 'rpc:fn_has_interface_privilege_in_org': answer }, connectStripe)
    expect(res.status).toBe(403)
    expect(json.error).toBe('You do not have permission to manage integrations in this organization.')
    expect(f.clientCalls('admin')).toEqual([])
    expect(providerCalls).toEqual([])
  })

  it('asks for UPDATE on INTEGRATIONS in that organization, on the caller’s own client', async () => {
    provider(() => stripeAccount)
    const { f } = await run(ALLOWED, connectStripe)
    expect(f.payloads['caller:rpc:fn_has_interface_privilege_in_org']).toEqual({ p_organization_id: ORG, p_interface_codes: ['INTEGRATIONS'], p_privilege_code: 'UPDATE' })
    expect(f.schemas.fn_has_interface_privilege_in_org).toBe('admin')
    // The caller is authorized before the service role does anything.
    expect(f.calls.indexOf('caller:rpc:fn_has_interface_privilege_in_org')).toBeLessThan(f.calls.indexOf('admin:rpc:fn_integration_store'))
  })

  it('asks for DELETE to disconnect', async () => {
    const { f } = await run({ ...ALLOWED, 'rpc:fn_integration_remove': { data: true, error: null } }, { action: 'disconnect', organizationId: ORG, provider: 'STRIPE' })
    expect((f.payloads['caller:rpc:fn_has_interface_privilege_in_org'] as { p_privilege_code: string }).p_privilege_code).toBe('DELETE')
  })

  it.each([
    [{ ...connectStripe, action: 'delete_everything' }],
    [{ ...connectStripe, provider: 'PAYPAL' }],
    [{ ...connectStripe, organizationId: '178' }],
    [{ ...connectStripe, organizationId: -1 }],
    [{ action: 'connect', organizationId: ORG, provider: 'GOOGLE' }],
    [{ action: 'oauth_start', organizationId: ORG, provider: 'STRIPE' }],
  ])('refuses a malformed request before asking anyone: %j', async (body) => {
    const { f, res } = await run(ALLOWED, body)
    expect(res.status).toBe(400)
    expect(f.calls).toEqual([])
  })
})

describe('manage-integration: Stripe', () => {
  it('stores a key only after Stripe accepted it, and never returns it', async () => {
    provider(() => stripeAccount)
    const { f, res, text, json } = await run(ALLOWED, connectStripe)
    expect(res.status).toBe(200)
    expect(json).toEqual({ provider: 'STRIPE', status: 'CONNECTED', message: 'Connected to the Stripe account Acme Ltd (test mode).' })
    expect(text).not.toContain(STRIPE_KEY)
    expect(providerCalls[0].url).toBe('https://api.stripe.com/v1/account')
    expect((providerCalls[0].init?.headers as Record<string, string>).Authorization).toBe(`Bearer ${STRIPE_KEY}`)
    expect(f.payloads['admin:rpc:fn_integration_store']).toEqual({
      p_organization_id: ORG, p_provider_code: 'STRIPE',
      p_config: { account_id: 'acct_123', account_name: 'Acme Ltd', livemode: false, key_type: 'secret' },
      p_secret: STRIPE_KEY, p_secret_hint: '…StUv', p_connected_by: CALLER.data.user.id, p_check_ok: true,
      p_check_message: 'Connected to the Stripe account Acme Ltd (test mode).',
    })
  })

  it('does not store a key Stripe rejected', async () => {
    provider(() => ({ status: 401, body: { error: { message: 'Invalid API Key provided: sk_test_***' } } }))
    const { f, res, json } = await run(ALLOWED, connectStripe)
    expect(res.status).toBe(422)
    expect(json.error).toBe('Stripe rejected this key. Check that it was copied in full and has not been rolled.')
    expect(f.calls).not.toContain('admin:rpc:fn_integration_store')
  })

  it('accepts a restricted key that cannot read account details', async () => {
    provider(() => ({ status: 403 }))
    const { f, res } = await run(ALLOWED, { ...connectStripe, credentials: { secretKey: 'rk_live_51AbCdEfGhIjKlMnOpQrStUv' } })
    expect(res.status).toBe(200)
    expect((f.payloads['admin:rpc:fn_integration_store'] as { p_config: unknown }).p_config).toEqual({ livemode: true, key_type: 'restricted' })
  })

  it.each(['pk_test_51AbCdEfGhIjKlMnOpQrStUv', 'not a key', '', 'sk_test_short'])('refuses %j before calling Stripe or the database', async (key) => {
    const { f, res } = await run(ALLOWED, { ...connectStripe, credentials: { secretKey: key } })
    expect(res.status).toBe(400)
    expect(f.calls).toEqual([])
    expect(providerCalls).toEqual([])
  })

  it('changes nothing when Stripe cannot be reached', async () => {
    provider(() => new TypeError('network down'))
    const { f, res, json } = await run(ALLOWED, connectStripe)
    expect(res.status).toBe(502)
    expect(json.error).toBe('Stripe could not be reached. Nothing was changed; try again in a moment.')
    expect(f.calls).not.toContain('admin:rpc:fn_integration_store')
  })

  it('re-tests with the stored key and records the result', async () => {
    provider(() => stripeAccount)
    const script: Script = { ...ALLOWED, 'rpc:fn_integration_secret': { data: STRIPE_KEY, error: null }, 'rpc:fn_integration_record_check': { data: true, error: null } }
    const { f, res, text } = await run(script, { action: 'test', organizationId: ORG, provider: 'STRIPE' })
    expect(res.status).toBe(200)
    expect(text).not.toContain(STRIPE_KEY)
    expect(f.payloads['admin:rpc:fn_integration_record_check']).toMatchObject({ p_check_ok: true, p_config_patch: { account_name: 'Acme Ltd' } })
  })

  it('a re-test Stripe refuses marks the connection for attention and keeps its settings', async () => {
    provider(() => ({ status: 401 }))
    const script: Script = { ...ALLOWED, 'rpc:fn_integration_secret': { data: STRIPE_KEY, error: null }, 'rpc:fn_integration_record_check': { data: true, error: null } }
    const { f, json } = await run(script, { action: 'test', organizationId: ORG, provider: 'STRIPE' })
    expect(json.status).toBe('ATTENTION')
    expect(f.payloads['admin:rpc:fn_integration_record_check']).toMatchObject({ p_check_ok: false, p_config_patch: {} })
  })

  it('a re-test while Stripe is unreachable records nothing', async () => {
    provider(() => new TypeError('network down'))
    const script: Script = { ...ALLOWED, 'rpc:fn_integration_secret': { data: STRIPE_KEY, error: null } }
    const { f, res } = await run(script, { action: 'test', organizationId: ORG, provider: 'STRIPE' })
    expect(res.status).toBe(502)
    expect(f.calls).not.toContain('admin:rpc:fn_integration_record_check')
  })

  it('a re-test of something not connected says so', async () => {
    const { res, json } = await run({ ...ALLOWED, 'rpc:fn_integration_secret': { data: null, error: null } }, { action: 'test', organizationId: ORG, provider: 'STRIPE' })
    expect(res.status).toBe(404)
    expect(json.error).toBe('This integration is not connected.')
  })
})

describe('manage-integration: Mapbox', () => {
  const valid: Reply = { status: 200, body: { code: 'TokenValid', token: { usage: 'pk', user: 'acme' } } }

  it('stores a valid public token in the settings, with no Vault secret', async () => {
    provider(() => valid)
    const { f, res } = await run(ALLOWED, connectMapbox)
    expect(res.status).toBe(200)
    expect(providerCalls[0].url).toBe(`https://api.mapbox.com/tokens/v2?access_token=${encodeURIComponent(MAPBOX_TOKEN)}`)
    expect(f.payloads['admin:rpc:fn_integration_store']).toMatchObject({
      p_provider_code: 'MAPBOX', p_secret: null, p_config: { public_token: MAPBOX_TOKEN, account: 'acme' },
    })
  })

  it('refuses a secret token: it would end up in browsers', async () => {
    const { f, res, json } = await run(ALLOWED, { ...connectMapbox, credentials: { publicToken: 'sk.eyJ1IjoiYWNtZSJ9.c2VjcmV0' } })
    expect(res.status).toBe(400)
    expect(json.error).toContain('That is a secret token')
    expect(f.calls).toEqual([])
  })

  it.each([
    [{ status: 401, body: { code: 'TokenInvalid' } }, 'it is not valid'],
    [{ status: 200, body: { code: 'TokenExpired' } }, 'it has expired'],
    [{ status: 200, body: { code: 'TokenRevoked' } }, 'it was revoked'],
  ])('does not store a token Mapbox refuses (%j)', async (reply, why) => {
    provider(() => reply)
    const { f, res, json } = await run(ALLOWED, connectMapbox)
    expect(res.status).toBe(422)
    expect(json.error).toBe(`Mapbox did not accept this token: ${why}.`)
    expect(f.calls).not.toContain('admin:rpc:fn_integration_store')
  })

  it('re-tests the token kept in the settings', async () => {
    provider(() => valid)
    const script: Script = {
      ...ALLOWED,
      'from:organization_integration.select': { data: { config: { public_token: MAPBOX_TOKEN } }, error: null },
      'rpc:fn_integration_record_check': { data: true, error: null },
    }
    const { res, json } = await run(script, { action: 'test', organizationId: ORG, provider: 'MAPBOX' })
    expect(res.status).toBe(200)
    expect(json.status).toBe('CONNECTED')
  })
})

describe('manage-integration: Google', () => {
  const start = { action: 'oauth_start', organizationId: ORG, provider: 'GOOGLE', returnOrigin: 'http://localhost:5174' }

  it('returns Google’s consent URL with PKCE and offline access, and stores only the state’s hash', async () => {
    const { f, res, json } = await run(ALLOWED, start)
    expect(res.status).toBe(200)
    const url = new URL(json.authorizeUrl)
    expect(url.origin + url.pathname).toBe('https://accounts.google.com/o/oauth2/v2/auth')
    const p = url.searchParams
    expect(p.get('client_id')).toBe(EXTRA_ENV.GOOGLE_OAUTH_CLIENT_ID)
    expect(p.get('redirect_uri')).toBe('https://project.supabase.test/functions/v1/integration-oauth-callback')
    expect(p.get('scope')).toBe('openid email profile')
    expect(p.get('code_challenge_method')).toBe('S256')
    expect(p.get('access_type')).toBe('offline')
    expect(p.get('prompt')).toBe('consent')
    const begun = f.payloads['admin:rpc:fn_integration_oauth_begin'] as Record<string, string>
    expect(begun.p_state_hash).toMatch(/^[0-9a-f]{64}$/)
    expect(begun.p_state_hash).not.toBe(p.get('state'))
    expect(begun.p_code_verifier).not.toBe(p.get('code_challenge'))
    expect(begun).toMatchObject({ p_organization_id: ORG, p_provider_code: 'GOOGLE', p_auth_user_id: CALLER.data.user.id, p_return_origin: 'http://localhost:5174' })
  })

  it('refuses a return address that is not on the allowlist', async () => {
    const { f, res, json } = await run(ALLOWED, { ...start, returnOrigin: 'https://evil.test' })
    expect(res.status).toBe(400)
    expect(json.error).toContain('not allowed to connect Google')
    expect(f.calls).toEqual([])
  })

  it('says plainly when the platform has no Google OAuth client', async () => {
    delete ENV.GOOGLE_OAUTH_CLIENT_SECRET
    const { f, res, json } = await run(ALLOWED, start)
    expect(res.status).toBe(503)
    expect(json.error).toContain('Google sign-in is not set up for this platform yet')
    expect(f.calls).toEqual([])
  })

  it('disconnecting revokes the token at Google, then removes the connection', async () => {
    provider(() => ({ status: 200 }))
    const script: Script = { ...ALLOWED, 'rpc:fn_integration_secret': { data: '1//refresh-token', error: null }, 'rpc:fn_integration_remove': { data: true, error: null } }
    const { f, json } = await run(script, { action: 'disconnect', organizationId: ORG, provider: 'GOOGLE' })
    expect(json).toEqual({ provider: 'GOOGLE', removed: true, revokedAtProvider: true })
    expect(providerCalls[0].url).toBe('https://oauth2.googleapis.com/revoke')
    expect(f.calls.indexOf('admin:rpc:fn_integration_secret')).toBeLessThan(f.calls.indexOf('admin:rpc:fn_integration_remove'))
  })

  it('a failed revoke at Google does not block the disconnect', async () => {
    provider(() => new TypeError('network down'))
    const script: Script = { ...ALLOWED, 'rpc:fn_integration_secret': { data: '1//refresh-token', error: null }, 'rpc:fn_integration_remove': { data: true, error: null } }
    const { json } = await run(script, { action: 'disconnect', organizationId: ORG, provider: 'GOOGLE' })
    expect(json).toEqual({ provider: 'GOOGLE', removed: true, revokedAtProvider: false })
  })
})

describe('manage-integration: what reaches the log', () => {
  it('a database failure is logged with a correlation id, never the key', async () => {
    provider(() => stripeAccount)
    const errors: string[] = []
    vi.spyOn(console, 'error').mockImplementation((m: string) => { errors.push(m) })
    const { res, json, text } = await run({ ...ALLOWED, 'rpc:fn_integration_store': { data: null, error: { message: 'vault unavailable' } } }, connectStripe)
    expect(res.status).toBe(500)
    expect(json.correlation_id).toMatch(/^[0-9a-f-]{36}$/)
    expect(text).not.toContain('vault unavailable')
    expect(errors.join('\n')).toContain(json.correlation_id)
    expect(errors.join('\n')).not.toContain(STRIPE_KEY)
  })
})

describe('manage-integration: Twilio', () => {
  const SID = 'AC' + '0123456789abcdef'.repeat(2)
  const KEY = 'SK' + 'fedcba9876543210'.repeat(2)
  const SECRET = 'Zx9'.repeat(10) + 'Qq'
  const connectTwilio = { action: 'connect', organizationId: ORG, provider: 'TWILIO', credentials: { accountSid: SID, apiKeySid: KEY, secret: SECRET } }
  const account: Reply = { status: 200, body: { sid: SID, friendly_name: 'Acme Ops', status: 'active', type: 'Full' } }

  it('checks the API key against the account with Basic auth, stores the secret in Vault and the SIDs in config', async () => {
    provider(() => account)
    const { f, res, json, text } = await run(ALLOWED, connectTwilio)
    expect(res.status).toBe(200)
    expect(json.message).toBe('Connected to the Twilio account Acme Ops.')
    expect(text).not.toContain(SECRET)
    expect(providerCalls[0].url).toBe(`https://api.twilio.com/2010-04-01/Accounts/${SID}.json`)
    expect((providerCalls[0].init?.headers as Record<string, string>).Authorization).toBe(`Basic ${btoa(`${KEY}:${SECRET}`)}`)
    expect(f.payloads['admin:rpc:fn_integration_store']).toEqual({
      p_organization_id: ORG, p_provider_code: 'TWILIO',
      p_config: { account_sid: SID, api_key_sid: KEY, account_name: 'Acme Ops', account_status: 'active', account_type: 'Full', credential_type: 'api_key' },
      p_secret: SECRET, p_secret_hint: `…${SECRET.slice(-4)}`, p_connected_by: CALLER.data.user.id, p_check_ok: true,
      p_check_message: 'Connected to the Twilio account Acme Ops.',
    })
  })

  it('without an API Key SID the secret is the Auth Token, sent as the Account SID’s password', async () => {
    provider(() => account)
    const { f } = await run(ALLOWED, { ...connectTwilio, credentials: { accountSid: SID, secret: SECRET } })
    expect((providerCalls[0].init?.headers as Record<string, string>).Authorization).toBe(`Basic ${btoa(`${SID}:${SECRET}`)}`)
    expect((f.payloads['admin:rpc:fn_integration_store'] as { p_config: { credential_type: string } }).p_config.credential_type).toBe('auth_token')
  })

  it.each([
    [{ accountSid: 'AC123', secret: SECRET }],
    [{ accountSid: SID, apiKeySid: 'not-a-key', secret: SECRET }],
    [{ accountSid: SID, secret: 'short' }],
    [{ accountSid: SID }],
  ])('refuses %j before calling Twilio or the database', async (credentials) => {
    const { f, res } = await run(ALLOWED, { ...connectTwilio, credentials })
    expect(res.status).toBe(400)
    expect(f.calls).toEqual([])
    expect(providerCalls).toEqual([])
  })

  it.each([
    [{ status: 401 }, 'Twilio rejected this API key.'],
    [{ status: 404 }, 'not for this Account SID'],
    [{ status: 200, body: { friendly_name: 'Acme Ops', status: 'suspended' } }, 'is suspended'],
  ])('does not store credentials Twilio refuses (%j)', async (reply, message) => {
    provider(() => reply as Reply)
    const { f, res, json } = await run(ALLOWED, connectTwilio)
    expect(res.status).toBe(422)
    expect(json.error).toContain(message)
    expect(f.calls).not.toContain('admin:rpc:fn_integration_store')
  })

  it('re-tests with the SIDs from config and the secret from Vault', async () => {
    provider(() => account)
    const script: Script = {
      ...ALLOWED,
      'rpc:fn_integration_secret': { data: SECRET, error: null },
      'from:organization_integration.select': { data: { config: { account_sid: SID, api_key_sid: KEY } }, error: null },
      'rpc:fn_integration_record_check': { data: true, error: null },
    }
    const { res, json } = await run(script, { action: 'test', organizationId: ORG, provider: 'TWILIO' })
    expect(res.status).toBe(200)
    expect(json.status).toBe('CONNECTED')
    expect((providerCalls[0].init?.headers as Record<string, string>).Authorization).toBe(`Basic ${btoa(`${KEY}:${SECRET}`)}`)
  })

  it('disconnecting does not try to revoke anything at Twilio', async () => {
    const { json } = await run({ ...ALLOWED, 'rpc:fn_integration_remove': { data: true, error: null } }, { action: 'disconnect', organizationId: ORG, provider: 'TWILIO' })
    expect(json).toEqual({ provider: 'TWILIO', removed: true, revokedAtProvider: null })
    expect(providerCalls).toEqual([])
  })
})

describe('manage-integration: Outlook (Microsoft)', () => {
  const start = { action: 'oauth_start', organizationId: ORG, provider: 'OUTLOOK', returnOrigin: 'http://localhost:5174' }

  it('returns Microsoft’s consent URL with PKCE and identity-only scopes, and stores only the state’s hash', async () => {
    const { f, res, json } = await run(ALLOWED, start)
    expect(res.status).toBe(200)
    const url = new URL(json.authorizeUrl)
    expect(url.origin + url.pathname).toBe('https://login.microsoftonline.com/common/oauth2/v2.0/authorize')
    const p = url.searchParams
    expect(p.get('client_id')).toBe('ms-client-id')
    expect(p.get('redirect_uri')).toBe('https://project.supabase.test/functions/v1/integration-oauth-callback')
    expect(p.get('scope')).toBe('openid email profile offline_access User.Read')
    expect(p.get('code_challenge_method')).toBe('S256')
    expect(p.get('response_mode')).toBe('query')
    expect(f.payloads['admin:rpc:fn_integration_oauth_begin']).toMatchObject({ p_provider_code: 'OUTLOOK', p_return_origin: 'http://localhost:5174' })
  })

  it('uses a configured tenant, and ignores one that is not a tenant', async () => {
    ENV.MICROSOFT_OAUTH_TENANT = 'organizations'
    let { json } = await run(ALLOWED, start)
    expect(new URL(json.authorizeUrl).pathname).toBe('/organizations/oauth2/v2.0/authorize')
    ENV.MICROSOFT_OAUTH_TENANT = '../evil?x='
    ;({ json } = await run(ALLOWED, start))
    expect(new URL(json.authorizeUrl).pathname).toBe('/common/oauth2/v2.0/authorize')
    delete ENV.MICROSOFT_OAUTH_TENANT
  })

  it('says plainly when the platform has no Microsoft OAuth client', async () => {
    delete ENV.MICROSOFT_OAUTH_CLIENT_ID
    const { f, res, json } = await run(ALLOWED, start)
    expect(res.status).toBe(503)
    expect(json.error).toContain('Microsoft sign-in is not set up for this platform yet')
    expect(f.calls).toEqual([])
  })

  it('refuses a key-style connect: Outlook connects only through the consent screen', async () => {
    const { f, res } = await run(ALLOWED, { action: 'connect', organizationId: ORG, provider: 'OUTLOOK', credentials: { secretKey: 'x' } })
    expect(res.status).toBe(400)
    expect(f.calls).toEqual([])
  })

  it('a re-test keeps the rotated refresh token Microsoft hands back, before recording the result', async () => {
    provider(() => ({ status: 200, body: { access_token: 'eyJ.access', refresh_token: 'new-refresh' } }))
    const script: Script = {
      ...ALLOWED,
      'rpc:fn_integration_secret': { data: 'old-refresh', error: null },
      'rpc:fn_integration_rotate_secret': { data: true, error: null },
      'rpc:fn_integration_record_check': { data: true, error: null },
    }
    const { f, res, json, text } = await run(script, { action: 'test', organizationId: ORG, provider: 'OUTLOOK' })
    expect(res.status).toBe(200)
    expect(json).toEqual({ provider: 'OUTLOOK', status: 'CONNECTED', message: 'Microsoft accepted the connection.' })
    expect(text).not.toContain('new-refresh')
    expect(providerCalls[0].url).toBe('https://login.microsoftonline.com/common/oauth2/v2.0/token')
    expect(new URLSearchParams(String(providerCalls[0].init?.body)).get('grant_type')).toBe('refresh_token')
    expect(f.payloads['admin:rpc:fn_integration_rotate_secret']).toEqual({ p_organization_id: ORG, p_provider_code: 'OUTLOOK', p_secret: 'new-refresh' })
    expect(f.calls.indexOf('admin:rpc:fn_integration_rotate_secret')).toBeLessThan(f.calls.indexOf('admin:rpc:fn_integration_record_check'))
  })

  it('a revoked Outlook connection is marked for attention', async () => {
    provider(() => ({ status: 400, body: { error: 'invalid_grant' } }))
    const script: Script = { ...ALLOWED, 'rpc:fn_integration_secret': { data: 'old-refresh', error: null }, 'rpc:fn_integration_record_check': { data: true, error: null } }
    const { f, json } = await run(script, { action: 'test', organizationId: ORG, provider: 'OUTLOOK' })
    expect(json.status).toBe('ATTENTION')
    expect(f.calls).not.toContain('admin:rpc:fn_integration_rotate_secret')
  })

  it('disconnecting removes the connection without calling Microsoft (there is no per-app revoke)', async () => {
    const { json } = await run({ ...ALLOWED, 'rpc:fn_integration_remove': { data: true, error: null } }, { action: 'disconnect', organizationId: ORG, provider: 'OUTLOOK' })
    expect(json).toEqual({ provider: 'OUTLOOK', removed: true, revokedAtProvider: null })
    expect(providerCalls).toEqual([])
  })
})
