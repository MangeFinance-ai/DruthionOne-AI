// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { CALLER, fake, loadHandler, post, type Fake, type Script } from '../_test-support/fake-supabase'

const mocked = vi.hoisted(() => ({ createClient: (() => undefined) as unknown as Fake['createClient'] }))
vi.mock('https://esm.sh/@supabase/supabase-js@2.57.4', () => ({ createClient: (...a: Parameters<Fake['createClient']>) => mocked.createClient(...a) }))

const TARGET = '22222222-2222-4222-8222-222222222222'
const VALID = { authUserId: TARGET, password: 'Correct-Horse-9-Battery', mustChangePassword: true }
const ALLOWED: Script = { 'auth.getUser': CALLER, 'rpc:fn_can_reset_user_credentials': { data: true }, 'auth.admin.getUserById': { data: { user: { id: TARGET } } } }

async function run(script: Script, body: unknown = VALID) {
  const f: Fake = fake(script)
  mocked.createClient = f.createClient
  const handler = await loadHandler(() => import('./index'))
  const res = await handler(post(body))
  return { f, res, text: await res.text() }
}

describe('set-user-password', () => {
  beforeEach(() => vi.unstubAllGlobals())

  it('refuses when the DB says the caller does not strictly dominate the target -- and never reads the target or touches Auth', async () => {
    const { f, res } = await run({ 'auth.getUser': CALLER, 'rpc:fn_can_reset_user_credentials': { data: false } })
    expect(res.status).toBe(403)
    expect(f.clientCalls('admin')).toEqual([])
  })

  it('gives ONE response for every refusal, so it cannot be used to probe which Auth users exist', async () => {
    const other = '33333333-3333-4333-8333-333333333333'
    const refuse = { 'auth.getUser': CALLER, 'rpc:fn_can_reset_user_credentials': { data: false } }
    const a = await run(refuse, { ...VALID, authUserId: TARGET })
    const b = await run(refuse, { ...VALID, authUserId: other })
    expect(a.res.status).toBe(b.res.status)
    expect(a.text).toBe(b.text)
  })

  it('fails closed (not open, not a probe-able no) when the authorization check itself errors', async () => {
    const { f, res } = await run({ 'auth.getUser': CALLER, 'rpc:fn_can_reset_user_credentials': { error: { message: 'db down' } } })
    expect(res.status).toBe(503)
    expect(f.clientCalls('admin')).toEqual([])
  })

  it('asks the database about THIS Auth user, on the caller client, before any service-role call', async () => {
    const { f, res } = await run(ALLOWED)
    expect(res.status).toBe(200)
    expect(f.payloads['caller:rpc:fn_can_reset_user_credentials']).toEqual({ p_target_auth_user_id: TARGET })
    expect(f.calls.findIndex((c) => c.startsWith('admin:'))).toBeGreaterThan(f.calls.indexOf('caller:rpc:fn_can_reset_user_credentials'))
    expect(f.calls.indexOf('admin:auth.admin.updateUserById')).toBeGreaterThan(f.calls.indexOf('admin:auth.admin.getUserById'))
  })

  it('sets the password on exactly the authorized Auth user', async () => {
    const { f } = await run(ALLOWED)
    expect(f.payloads['admin:auth.admin.updateUserById']).toMatchObject({ id: TARGET, attrs: { password: VALID.password } })
  })

  it('sets the forced-change flag on AUTH (app_metadata), in the SAME call as the password -- true when asked, and explicitly false otherwise', async () => {
    const forced = await run(ALLOWED, { ...VALID, mustChangePassword: true })
    expect(forced.f.payloads['admin:auth.admin.updateUserById']).toEqual({ id: TARGET, attrs: { password: VALID.password, app_metadata: { must_change_password: true } } })
    expect(forced.f.calls.filter((c) => c === 'admin:auth.admin.updateUserById')).toHaveLength(1)      // one call: the two cannot disagree
    const permanent = await run(ALLOWED, { ...VALID, mustChangePassword: false })
    expect((permanent.f.payloads['admin:auth.admin.updateUserById'] as { attrs: { app_metadata: unknown } }).attrs.app_metadata).toEqual({ must_change_password: false })   // clears an earlier flag
    const omitted = await run(ALLOWED, { authUserId: TARGET, password: VALID.password })               // flag not mentioned at all
    expect((omitted.f.payloads['admin:auth.admin.updateUserById'] as { attrs: { app_metadata: unknown } }).attrs.app_metadata).toEqual({ must_change_password: false })
  })

  it('records the actor and target by Auth UUID, and never the password', async () => {
    const { f, text } = await run(ALLOWED)
    const event = f.payloads['admin:from:user_activation_event.insert'] as { auth_user_id: string; event_type: string; metadata: Record<string, unknown> }
    expect(event.event_type).toBe('PASSWORD_SET_BY_ADMIN')
    expect(event.auth_user_id).toBe(TARGET)
    expect(event.metadata).toEqual({ actor_auth_user_id: CALLER.data.user.id, must_change_password: true })
    expect(JSON.stringify(event)).not.toContain(VALID.password)
    expect(JSON.parse(text)).toEqual({ success: true, audited: true })
  })

  it('discloses "no login" only AFTER authorization', async () => {
    const authorized = await run({ ...ALLOWED, 'auth.admin.getUserById': { data: { user: null }, error: { message: 'not found' } } })
    expect(authorized.res.status).toBe(400)
    const refused = await run({ 'auth.getUser': CALLER, 'rpc:fn_can_reset_user_credentials': { data: false } })
    expect(refused.res.status).toBe(403)
    expect(refused.text).not.toMatch(/no login/i)
  })

  it('does not echo Auth error text', async () => {
    const { res, text } = await run({ ...ALLOWED, 'auth.admin.updateUserById': { error: { message: 'Password should not contain user@secret.example' } } })
    expect(res.status).toBe(500)
    expect(text).not.toContain('secret.example')
  })

  it('rejects a weak password or a bad Auth user id before any database call', async () => {
    for (const bad of [{ ...VALID, password: 'ab1' }, { ...VALID, password: 'nodigitshere-long' }, { ...VALID, authUserId: 'not-a-uuid' }, { ...VALID, authUserId: 42 }, { password: VALID.password }]) {
      const { f, res } = await run(ALLOWED, bad)
      expect(res.status).toBe(400)
      expect(f.calls.filter((c) => c !== 'caller:auth.getUser')).toEqual([])
    }
  })
})
