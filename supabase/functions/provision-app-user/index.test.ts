// @vitest-environment node
import { webcrypto } from 'node:crypto'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { CALLER, ENV, fake, loadHandler, post, type Fake, type Script } from '../_test-support/fake-supabase'

const mocked = vi.hoisted(() => ({ createClient: (() => undefined) as unknown as Fake['createClient'] }))
vi.mock('https://esm.sh/@supabase/supabase-js@2.57.4', () => ({ createClient: (...a: Parameters<Fake['createClient']>) => mocked.createClient(...a) }))

const PAYLOAD = '<img src=x onerror=alert(1)>"\'&'
const PROFILE = { user_id: 5, auth_user_id: 'auth-5', email: 'jane@acme.example', invitation_email: 'jane.personal@example.test', display_name: 'Jane Doe', user_code: 'USR000005', status: true }
const REQUEST = { status: 'Approved', work_email: 'Jane@Acme.example', personal_email: 'jane.personal@example.test' }
const RPC_OK = { data: { app_user_id: 5, email: 'jane@acme.example', roles_granted: 2, employee_linked: true } }

/** app_user.select is read twice on the provision path: first the duplicate check (must find nothing), then the new profile. */
function twoReads(first: unknown, second: unknown) {
  let n = 0
  return () => ({ data: n++ === 0 ? first : second })
}
const PROVISION: () => Script = () => ({
  'auth.getUser': CALLER,
  'rpc:fn_is_confirmed_administrator': { data: true },
  'from:user_creation_request.select': { data: REQUEST },
  'from:app_user.select': twoReads(null, PROFILE),
  'auth.admin.createUser': { data: { user: { id: 'auth-new' } } },
  'rpc:fn_provision_app_user_from_request': RPC_OK,
})

let emails: { html: string; to: string[]; after: string[] }[]
let f: Fake

async function run(script: Script, body: unknown, opts: { emailOk?: boolean } = {}) {
  f = fake(script)
  mocked.createClient = f.createClient
  vi.stubGlobal('fetch', vi.fn(async (_url: string, init: { body: string }) => {
    emails.push({ ...JSON.parse(init.body), after: [...f.calls] })
    return { ok: opts.emailOk !== false }
  }))
  const handler = await loadHandler(() => import('./index'))
  const res = await handler(post(body))
  return { res, text: await res.text(), f }
}

describe('provision-app-user -- provision (Auth user first, one transaction, email after commit)', () => {
  beforeEach(() => { emails = []; vi.stubGlobal('crypto', webcrypto) })
  afterEach(() => vi.unstubAllGlobals())

  it('refuses anyone who is not a confirmed administrator, with ZERO service-role calls', async () => {
    const { res } = await run({ ...PROVISION(), 'rpc:fn_is_confirmed_administrator': { data: false } }, { requestId: 1 })
    expect(res.status).toBe(403)
    expect(f.clientCalls('admin')).toEqual([])
    expect(emails).toHaveLength(0)
  })

  it('creates the Auth user BEFORE the RPC, sends the email AFTER it, and marks Invitation Sent last', async () => {
    const { res, text } = await run(PROVISION(), { requestId: 1 })
    expect(res.status).toBe(200)
    const create = f.calls.indexOf('admin:auth.admin.createUser')
    const rpc = f.calls.indexOf('caller:rpc:fn_provision_app_user_from_request')
    expect(create).toBeGreaterThan(-1)
    expect(create).toBeLessThan(rpc)
    expect(emails).toHaveLength(1)
    expect(emails[0].after).toContain('caller:rpc:fn_provision_app_user_from_request')      // the email was sent AFTER the RPC returned
    expect(f.calls.indexOf('admin:from:user_creation_request.update')).toBeGreaterThan(rpc)
    expect(JSON.parse(text)).toMatchObject({ success: true, provisioned: true, app_user_id: 5, roles_granted: 2, employee_linked: true })
  })

  it('creates the Auth user with the request\'s LOGIN email (work email first) and a server secret; the RPC receives that exact Auth UUID', async () => {
    await run(PROVISION(), { requestId: 1 })
    const attrs = f.payloads['admin:auth.admin.createUser'] as { email: string; password: string; email_confirm: boolean }
    expect(attrs.email).toBe('jane@acme.example')
    expect(attrs.password).toMatch(/^[0-9a-f]{64}$/)
    expect(f.payloads['caller:rpc:fn_provision_app_user_from_request']).toEqual({ p_request_id: 1, p_auth_user_id: 'auth-new' })
  })

  it('falls back to the personal email as the login when the request has no work email (unchanged live rule)', async () => {
    await run({ ...PROVISION(), 'from:user_creation_request.select': { data: { ...REQUEST, work_email: null } } }, { requestId: 1 })
    expect((f.payloads['admin:auth.admin.createUser'] as { email: string }).email).toBe('jane.personal@example.test')
  })

  it('a FAILED provisioning deletes the minted Auth user, sends NO email, writes no invitation and never marks the request', async () => {
    const { res, text } = await run({ ...PROVISION(), 'rpc:fn_provision_app_user_from_request': { error: { message: 'A requested role could not be granted.' } } }, { requestId: 1 })
    expect(res.status).toBe(400)
    expect(f.payloads['admin:auth.admin.deleteUser']).toBe('auth-new')
    expect(emails).toHaveLength(0)
    expect(f.calls).not.toContain('admin:from:user_invitation.insert')
    expect(f.calls).not.toContain('admin:from:user_creation_request.update')
    expect(f.calls).not.toContain('admin:from:app_user.update')
    expect(JSON.parse(text).correlation_id).toMatch(/^[0-9a-f-]{36}$/)
  })

  it('rolls back cleanly for EACH failing step -- membership, employee link, role -- leaving no Auth user, email or state', async () => {
    for (const message of [
      'Cannot create an active membership for user 5 and organization 9.',                      // membership step
      'The requesting employee was not found, belongs to a different organization, or already has a linked login.', // employee step
      'You do not have permission to assign access in organization 9.',                          // role step
    ]) {
      emails = []
      const { res, text } = await run({ ...PROVISION(), 'rpc:fn_provision_app_user_from_request': { error: { message } } }, { requestId: 1 })
      expect(res.status).toBe(400)
      expect(f.payloads['admin:auth.admin.deleteUser']).toBe('auth-new')
      expect(emails).toHaveLength(0)
      expect(f.calls.filter((c) => /admin:from:(user_invitation|user_creation_request|app_user)\.(insert|update)/.test(c))).toEqual([])
      expect(text).not.toMatch(/organization 9|user 5/)          // database text is never echoed
    }
  })

  it('passes through only allow-listed facts (role/application availability; the employee link)', async () => {
    const role = await run({ ...PROVISION(), 'rpc:fn_provision_app_user_from_request': { error: { message: 'Role 21 is not enabled for organization 9.' } } }, { requestId: 1 })
    expect(JSON.parse(role.text).error).toMatch(/application or role is not available/)
    const emp = await run({ ...PROVISION(), 'rpc:fn_provision_app_user_from_request': { error: { message: 'The requesting employee was not found, belongs to a different organization, or already has a linked login.' } } }, { requestId: 1 })
    expect(JSON.parse(emp.text).error).toMatch(/employee this request was raised for/)
  })

  it('when the cleanup also fails, escalates and never returns the dangling identity id', async () => {
    const { res, text } = await run({ ...PROVISION(), 'rpc:fn_provision_app_user_from_request': { error: { message: 'x' } }, 'auth.admin.deleteUser': { error: { message: 'nope' } } }, { requestId: 1 })
    expect(res.status).toBe(500)
    expect(text).not.toContain('auth-new')
    expect(emails).toHaveLength(0)
  })

  it('an email failure AFTER a committed provisioning does NOT undo it: no deleteUser, request not marked Invitation Sent', async () => {
    const { res, text } = await run(PROVISION(), { requestId: 1 }, { emailOk: false })
    expect(res.status).toBe(502)
    expect(JSON.parse(text)).toMatchObject({ provisioned: true, app_user_id: 5 })
    expect(f.calls).not.toContain('admin:auth.admin.deleteUser')
    expect(f.calls).not.toContain('admin:from:user_creation_request.update')
  })

  it('refuses a request that is not Approved, before minting anything', async () => {
    for (const status of ['Submitted', 'Provisioned', 'Rejected', 'Invitation Sent']) {
      const { res } = await run({ ...PROVISION(), 'from:user_creation_request.select': { data: { ...REQUEST, status } } }, { requestId: 1 })
      expect(res.status).toBe(400)
      expect(f.calls).not.toContain('admin:auth.admin.createUser')
    }
  })

  it('does not enumerate and never reuses an identity: an existing profile and an Auth "already registered" answer identically', async () => {
    const dupProfile = await run({ ...PROVISION(), 'from:app_user.select': { data: { user_id: 1 } } }, { requestId: 1 })
    const dupAuth = await run({ ...PROVISION(), 'auth.admin.createUser': { error: { message: 'A user with this email address has already been registered' } } }, { requestId: 1 })
    expect(dupProfile.res.status).toBe(409)
    expect(dupProfile.text).toBe(dupAuth.text)
    expect(dupProfile.f.calls).not.toContain('admin:auth.admin.createUser')
    expect(dupAuth.f.calls).not.toContain('caller:rpc:fn_provision_app_user_from_request')   // no RPC, no reuse
    expect(dupProfile.text).not.toContain('acme.example')
  })

  it('validates the request id and action without touching the service role', async () => {
    for (const bad of [{}, { requestId: 0 }, { requestId: 'x' }, { requestId: 1, action: 'send' }, { requestId: 1, action: 'wipe' }]) {
      const { res } = await run(PROVISION(), bad)
      expect(res.status).toBe(400)
      expect(f.clientCalls('admin')).toEqual([])
    }
  })
})

describe('provision-app-user -- send / cancel (the invitation, no longer an Auth minter)', () => {
  beforeEach(() => { emails = []; vi.stubGlobal('crypto', webcrypto) })
  afterEach(() => vi.unstubAllGlobals())
  const SEND: Script = {
    'auth.getUser': CALLER,
    'rpc:fn_is_confirmed_administrator': { data: true },
    'from:user_creation_request.select': { data: { status: 'Provisioned', created_app_user_id: 5 } },
    'from:app_user.select': { data: PROFILE },
  }

  it('sends the invitation and NEVER creates an Auth user', async () => {
    const { res } = await run(SEND, { requestId: 1, appUserId: 5 })
    expect(res.status).toBe(200)
    expect(emails).toHaveLength(1)
    expect(f.calls).not.toContain('admin:auth.admin.createUser')
    expect(emails[0].to).toEqual(['jane.personal@example.test'])
  })

  it('refuses a profile with no Auth identity (a legacy row) instead of minting one', async () => {
    const { res } = await run({ ...SEND, 'from:app_user.select': { data: { ...PROFILE, auth_user_id: null } } }, { requestId: 1, appUserId: 5 })
    expect(res.status).toBe(409)
    expect(f.calls).not.toContain('admin:auth.admin.createUser')
    expect(emails).toHaveLength(0)
  })

  it('escapes every user-controlled value interpolated into the invitation HTML', async () => {
    const { res } = await run({ ...SEND, 'from:app_user.select': { data: { ...PROFILE, email: `a${PAYLOAD}@x.test`, display_name: `Eve ${PAYLOAD}`, user_code: `USR${PAYLOAD}` } } }, { requestId: 1, appUserId: 5 })
    expect(res.status).toBe(200)
    const html = emails[0].html
    expect(html).not.toContain('<img')
    expect(html).not.toContain('onerror=alert(1)>')
    expect(html).toContain('Eve &lt;img src=x onerror=alert(1)&gt;&quot;&#39;&amp;')
    expect(html.match(/<a /g)).toHaveLength(1)
    expect(html).toContain(`href="${ENV.SITE_URL}/activate?token=`)
  })

  it('cancel cancels the tokens and reports -- not hides -- a refused status update (the live CHECK-constraint conflict)', async () => {
    const { res, text } = await run({ ...SEND, 'from:user_creation_request.update': { error: { message: 'violates check constraint "user_creation_request_status_check"' } } }, { requestId: 1, appUserId: 5, action: 'cancel' })
    expect(res.status).toBe(200)
    expect(JSON.parse(text)).toEqual({ success: true, statusUpdated: false })
    expect(f.calls).toContain('admin:from:user_invitation.update')
  })
})
