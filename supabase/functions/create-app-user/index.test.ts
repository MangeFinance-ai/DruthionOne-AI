// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { CALLER, fake, loadHandler, post, type Fake, type Script } from '../_test-support/fake-supabase'

const mocked = vi.hoisted(() => ({ createClient: (() => undefined) as unknown as Fake['createClient'] }))
vi.mock('https://esm.sh/@supabase/supabase-js@2.57.4', () => ({ createClient: (...a: Parameters<Fake['createClient']>) => mocked.createClient(...a) }))

const VALID = { email: 'New.Person@Example.com', displayName: 'New Person', organizationId: 7, roleId: 3 }
const AUTHORIZED: Script = { 'auth.getUser': CALLER, 'rpc:fn_can_manage_user_organization': { data: true } }

async function run(script: Script, body: unknown = VALID, headers?: Record<string, string>) {
  const f: Fake = fake(script)
  mocked.createClient = f.createClient
  const handler = await loadHandler(() => import('./index'))
  const res = await handler(post(body, headers))
  return { f, res, text: await res.text() }
}

describe('create-app-user', () => {
  beforeEach(() => vi.unstubAllGlobals())

  it('rejects an unauthorized caller with ZERO service-role calls -- nothing is minted, looked up or disclosed', async () => {
    const { f, res, text } = await run({ 'auth.getUser': CALLER, 'rpc:fn_can_manage_user_organization': { data: false } })
    expect(res.status).toBe(403)
    expect(f.clientCalls('admin')).toEqual([])
    expect(text).not.toContain('example.com')
  })

  it('rejects an invalid session before any authorization or service-role call', async () => {
    const { f, res } = await run({ 'auth.getUser': { data: { user: null } } })
    expect(res.status).toBe(401)
    expect(f.clientCalls('admin')).toEqual([])
    expect(f.calls).toEqual(['caller:auth.getUser'])
  })

  it('treats an authorization-check failure as unavailable, not as a yes and not as a no it can be probed with', async () => {
    const { f, res } = await run({ 'auth.getUser': CALLER, 'rpc:fn_can_manage_user_organization': { error: { message: 'boom' } } })
    expect(res.status).toBe(503)
    expect(f.clientCalls('admin')).toEqual([])
  })

  it('checks the ORGANIZATION-scoped CREATE privilege for the requested organization, on the caller client', async () => {
    const { f } = await run({ ...AUTHORIZED, 'auth.admin.createUser': { data: { user: { id: 'auth-1' } } }, 'rpc:fn_create_app_user_profile': { data: { user_id: 9 } } })
    expect(f.payloads['caller:rpc:fn_can_manage_user_organization']).toEqual({ p_organization_id: 7, p_privilege_code: 'CREATE' })
  })

  it('authorizes BEFORE the first service-role call, and the duplicate lookup BEFORE createUser', async () => {
    const { f, res } = await run({ ...AUTHORIZED, 'auth.admin.createUser': { data: { user: { id: 'auth-1' } } }, 'rpc:fn_create_app_user_profile': { data: { user_id: 9 } } })
    expect(res.status).toBe(200)
    const authz = f.calls.indexOf('caller:rpc:fn_can_manage_user_organization')
    expect(authz).toBeGreaterThan(-1)
    expect(f.calls.findIndex((c) => c.startsWith('admin:'))).toBeGreaterThan(authz)
    expect(f.calls.indexOf('admin:from:app_user.select')).toBeLessThan(f.calls.indexOf('admin:auth.admin.createUser'))
  })

  it('never lets the caller choose the new user\'s password: createUser gets a server-generated secret', async () => {
    const { f } = await run(
      { ...AUTHORIZED, 'auth.admin.createUser': { data: { user: { id: 'auth-1' } } }, 'rpc:fn_create_app_user_profile': { data: { user_id: 9 } } },
      { ...VALID, password: 'attacker-chosen' },
    )
    const attrs = f.payloads['admin:auth.admin.createUser'] as { password: string; email: string }
    expect(attrs.password).toMatch(/^[0-9a-f]{64}$/)
    expect(attrs.email).toBe('new.person@example.com')
  })

  it('does not enumerate: an existing app_user email and an Auth-level "already registered" give the identical response', async () => {
    const dupApp = await run({ ...AUTHORIZED, 'from:app_user.select': { data: { user_id: 1 } } })
    const dupAuth = await run({ ...AUTHORIZED, 'auth.admin.createUser': { error: { message: 'A user with this email address has already been registered' } } })
    expect(dupApp.res.status).toBe(409)
    expect(dupAuth.res.status).toBe(409)
    expect(dupApp.text).toBe(dupAuth.text)
    expect(dupApp.text).not.toContain('example.com')
    expect(dupApp.f.calls).not.toContain('admin:auth.admin.createUser')
  })

  it('does not echo database error text; it deletes the minted identity and returns only a correlation_id', async () => {
    const leak = 'An app user with the email victim@other-tenant.com already exists.'
    const { f, res, text } = await run({ ...AUTHORIZED, 'auth.admin.createUser': { data: { user: { id: 'auth-1' } } }, 'rpc:fn_create_app_user_profile': { error: { message: leak } } })
    expect(res.status).toBe(400)
    expect(text).not.toContain('victim@other-tenant.com')
    expect(text).not.toContain('auth-1')
    expect(JSON.parse(text).correlation_id).toMatch(/^[0-9a-f-]{36}$/)
    expect(f.calls).toContain('admin:auth.admin.deleteUser')
    expect(f.payloads['admin:auth.admin.deleteUser']).toBe('auth-1')
  })

  it('when even the cleanup fails, tells the caller to escalate but never puts the dangling identity id in the response', async () => {
    const { res, text } = await run({ ...AUTHORIZED, 'auth.admin.createUser': { data: { user: { id: 'auth-orphan' } } }, 'rpc:fn_create_app_user_profile': { error: { message: 'x' } }, 'auth.admin.deleteUser': { error: { message: 'nope' } } })
    expect(res.status).toBe(500)
    expect(text).not.toContain('auth-orphan')
    expect(JSON.parse(text).error).toMatch(/administrator attention/)
  })

  it('validates input shape without touching the service role', async () => {
    for (const bad of [{ ...VALID, email: 'not-an-email' }, { ...VALID, organizationId: 'x' }, { ...VALID, organizationId: 0 }, { ...VALID, displayName: '  ' }, { ...VALID, roleId: -4 }]) {
      const { f, res } = await run(AUTHORIZED, bad)
      expect(res.status).toBe(400)
      expect(f.clientCalls('admin')).toEqual([])
    }
  })
})
