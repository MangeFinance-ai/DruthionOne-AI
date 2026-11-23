// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { authorization, CALLER, fake, loadHandler, post, type Fake, type Script } from '../_test-support/fake-supabase'
import { mustChangePassword, PASSWORD_CHANGE_REQUIRED } from './session-guard'

/**
 * Supporting Edge boundary for AUTH-04 / AUTH-05: the forced-password-change guard in every Edge Function that acts on behalf of a signed-in caller.
 * A session whose account still holds a TEMPORARY password may change that password, refresh and sign out -- and nothing else. Each function
 * refuses it (403) BEFORE any service-role client exists and before any database call; change-own-password, the one function that REQUIRES the
 * flag, is unaffected.
 */
const mocked = vi.hoisted(() => ({ createClient: (() => undefined) as unknown as Fake['createClient'] }))
vi.mock('https://esm.sh/@supabase/supabase-js@2.57.4', () => ({ createClient: (...a: Parameters<Fake['createClient']>) => mocked.createClient(...a) }))

const FLAGGED = { data: { user: { ...CALLER.data.user, app_metadata: { must_change_password: true } } } }
const CLEAN = { data: { user: { ...CALLER.data.user, app_metadata: { must_change_password: false } } } }

async function call(fn: string, script: Script, body: unknown, bearer = authorization()) {
  const f: Fake = fake(script)
  mocked.createClient = f.createClient
  const handler = await loadHandler(() => import(`../${fn}/index`))
  // A request that passes the guard runs the function's OWN logic against a mostly unscripted fake, which may throw; that only proves it was not refused.
  const res = await handler(post(body, { Authorization: bearer })).catch(() => null)
  return { f, res: res ?? new Response(null, { status: 500 }), json: (res ? await res.json().catch(() => null) : null) as { error?: string } | null }
}

describe('the shared forced-password-change guard', () => {
  it('is true ONLY for app_metadata.must_change_password === true (boolean)', () => {
    expect(mustChangePassword({ app_metadata: { must_change_password: true } })).toBe(true)
    for (const user of [null, undefined, {}, { app_metadata: {} }, { app_metadata: { must_change_password: false } }, { app_metadata: { must_change_password: 'true' } },
      { app_metadata: { must_change_password: 1 } }, { user_metadata: { must_change_password: true } } as never]) {
      expect(mustChangePassword(user as never)).toBe(false)
    }
  })

  it('LOGIN-07 keeps an old flagged JWT denied after the Auth-server flag is clear, until the client refreshes', () => {
    expect(mustChangePassword(CLEAN.data.user, authorization(true))).toBe(true)
    expect(mustChangePassword(CLEAN.data.user, authorization(false))).toBe(false)
  })

  it('fails closed when an authenticated bearer token cannot be inspected', () => {
    expect(mustChangePassword(CLEAN.data.user, 'Bearer not-a-jwt')).toBe(true)
  })
})

describe('AUTH-04 / AUTH-05: every caller-acting Edge Function refuses a session that must still change its temporary password', () => {
  beforeEach(() => vi.unstubAllGlobals())
  const BODIES: Record<string, unknown> = {
    'provision-employee': { employee: { firstName: 'A', lastName: 'B', workEmail: 'a@b.test', hireDate: '2026-01-01' }, loginEmail: 'a@b.test', password: 'Sturdy-Pass-2026', clientRequestId: '88888888-2222-4333-8444-555555555555', access: [] },
    'onboard-organization': { organization: { code: 'X', name: 'X' }, adminEmail: 'a@b.test', adminFirstName: 'A', adminLastName: 'B' },
    'provision-from-request': { requestId: 1, action: 'provision' },
    'set-user-password': { authUserId: '11111111-1111-4111-8111-111111111111', password: 'Sturdy-Pass-2026' },
    'delete-organization': { organizationId: 1, confirmation: 'X', reason: 'test' },
  }
  for (const [fn, body] of Object.entries(BODIES)) {
    it(`${fn}: 403 with the reason, ZERO service-role calls, and nothing but the identity lookup`, async () => {
      const { f, res, json } = await call(fn, { 'auth.getUser': FLAGGED }, body)
      expect(res.status).toBe(403)
      expect(json?.error).toBe(PASSWORD_CHANGE_REQUIRED)
      expect(f.clientCalls('admin')).toEqual([])
      expect(f.calls).toEqual(['caller:auth.getUser'])
    })
    it(`${fn}: a session whose flag is FALSE is not refused by the guard (it reaches its own validation and authorization)`, async () => {
      const { json } = await call(fn, { 'auth.getUser': CLEAN }, body)
      expect(json?.error).not.toBe(PASSWORD_CHANGE_REQUIRED)
    })
    it(`${fn}: LOGIN-07 refuses an OLD JWT whose claim is still flagged even after Auth now reports the account clear`, async () => {
      const { f, res, json } = await call(fn, { 'auth.getUser': CLEAN }, body, authorization(true))
      expect(res.status).toBe(403)
      expect(json?.error).toBe(PASSWORD_CHANGE_REQUIRED)
      expect(f.clientCalls('admin')).toEqual([])
      expect(f.calls).toEqual(['caller:auth.getUser'])
    })
  }
})

describe('AUTH-03 / LOGIN-06: change-own-password is the ONE function that requires the flag, and a flagged session can still use it', () => {
  beforeEach(() => vi.unstubAllGlobals())
  it("changes the password AND clears the flag in ONE service-role call, for a flagged caller, on the caller's own id", async () => {
    const { f, res } = await call('change-own-password', { 'auth.getUser': FLAGGED }, { password: 'Sturdy-Pass-2026' })
    expect(res.status).toBe(200)
    expect(f.payloads['admin:auth.admin.updateUserById']).toEqual({ id: CALLER.data.user.id, attrs: { password: 'Sturdy-Pass-2026', app_metadata: { must_change_password: false } } })
  })
  it('refuses (409) an account that is NOT flagged, and touches nothing: it is not a second way to change a password', async () => {
    const { f, res } = await call('change-own-password', { 'auth.getUser': CLEAN }, { password: 'Sturdy-Pass-2026' })
    expect(res.status).toBe(409)
    expect(f.clientCalls('admin')).toEqual([])
  })
})
