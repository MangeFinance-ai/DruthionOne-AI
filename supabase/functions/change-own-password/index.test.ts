// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { fake, loadHandler, post, type Fake, type Script } from '../_test-support/fake-supabase'

const mocked = vi.hoisted(() => ({ createClient: (() => undefined) as unknown as Fake['createClient'] }))
vi.mock('https://esm.sh/@supabase/supabase-js@2.57.4', () => ({ createClient: (...a: Parameters<Fake['createClient']>) => mocked.createClient(...a) }))

const PW = 'Sturdy-Pass-2026'
const USER = 'aaaaaaaa-1111-4222-8333-444444444444'
const asUser = (meta: Record<string, unknown>) => ({ data: { user: { id: USER, ...meta } } })
const FLAGGED: Script = { 'auth.getUser': asUser({ app_metadata: { must_change_password: true } }) }

async function run(script: Script, body: unknown = { password: PW }, headers?: Record<string, string>) {
  const f: Fake = fake(script)
  mocked.createClient = f.createClient
  const handler = await loadHandler(() => import('./index'))
  const res = await handler(headers ? post(body, headers) : post(body))
  return { f, res, text: await res.text() }
}

describe('change-own-password', () => {
  beforeEach(() => vi.unstubAllGlobals())

  it('refuses a request with no Authorization header, and never builds the service-role client', async () => {
    const { f, res } = await run(FLAGGED, { password: PW }, {})
    expect(res.status).toBe(401)
    expect(f.calls).toEqual([])
  })

  it('refuses an invalid session with ZERO service-role calls', async () => {
    const { f, res } = await run({ 'auth.getUser': { data: { user: null } } })
    expect(res.status).toBe(401)
    expect(f.clientCalls('admin')).toEqual([])
  })

  it('does nothing unless the account is FLAGGED in app_metadata -- it is not a general way to change a password', async () => {
    const { f, res, text } = await run({ 'auth.getUser': asUser({ app_metadata: {} }) })
    expect(res.status).toBe(409)
    expect(f.clientCalls('admin')).toEqual([])
    expect(text).not.toContain(PW)
  })

  it('never trusts user_metadata, which the user can edit: a flag there alone is not a flag', async () => {
    const { f, res } = await run({ 'auth.getUser': asUser({ app_metadata: {}, user_metadata: { must_change_password: true } }) })
    expect(res.status).toBe(409)
    expect(f.clientCalls('admin')).toEqual([])
  })

  it('a user cannot un-flag themselves by editing user_metadata: app_metadata still decides', async () => {
    const { f, res } = await run({ 'auth.getUser': asUser({ app_metadata: { must_change_password: true }, user_metadata: { must_change_password: false } }) })
    expect(res.status).toBe(200)
    expect(f.calls).toContain('admin:auth.admin.updateUserById')
  })

  it('rejects a weak, missing or non-string password before any service-role call, and never echoes it', async () => {
    for (const weak of ['ab1', 'nodigitshere-abc', '123456', 12345678901234, undefined, null]) {
      const { f, res, text } = await run(FLAGGED, { password: weak })
      expect(res.status).toBe(400)
      expect(JSON.parse(text).error).toBe('Use at least 6 characters including a letter and a number.')
      expect(f.clientCalls('admin')).toEqual([])
      if (typeof weak === 'string') expect(text).not.toContain(weak)
    }
  })

  it('AUTH-03 / LOGIN-06: changes the password AND clears the flag in ONE service-role call, on the CALLER\'s own id', async () => {
    const { f, res, text } = await run(FLAGGED)
    expect(res.status).toBe(200)
    expect(f.clientCalls('admin')).toEqual(['admin:auth.admin.updateUserById'])                       // exactly one call
    expect(f.payloads['admin:auth.admin.updateUserById']).toEqual({ id: USER, attrs: { password: PW, app_metadata: { must_change_password: false } } })
    expect(JSON.parse(text)).toEqual({ success: true })
    expect(text).not.toContain(PW)
  })

  it('AUTH-03 / LOGIN-06: acts only on the caller: a user id in the body is ignored', async () => {
    const { f } = await run(FLAGGED, { password: PW, userId: 42, authUserId: 'someone-else', id: 'someone-else' })
    expect((f.payloads['admin:auth.admin.updateUserById'] as { id: string }).id).toBe(USER)
  })

  it('does not echo Auth error text; the reference goes to the log, not the response', async () => {
    const { res, text } = await run({ ...FLAGGED, 'auth.admin.updateUserById': { error: { message: 'Password should not contain jane@secret.example' } } })
    expect(res.status).toBe(500)
    expect(text).not.toContain('secret.example')
    expect(JSON.parse(text).correlation_id).toMatch(/^[0-9a-f-]{36}$/)
  })
})
