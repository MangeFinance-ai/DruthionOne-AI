// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { CALLER, fake, loadHandler, post, type Fake, type Script } from '../_test-support/fake-supabase'

const mocked = vi.hoisted(() => ({ createClient: (() => undefined) as unknown as Fake['createClient'] }))
vi.mock('https://esm.sh/@supabase/supabase-js@2.57.4', () => ({ createClient: (...a: Parameters<Fake['createClient']>) => mocked.createClient(...a) }))

const DEPT = '11111111-2222-4333-8444-555555555555'
const EMP = '77777777-2222-4333-8444-555555555555'
const PW = 'Sturdy-Pass-2026'
const REQ = '88888888-2222-4333-8444-555555555555'
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const VALID = {
  employee: { firstName: 'Ana', lastName: 'Lopez', workEmail: 'ana@acme.example', hireDate: '2026-10-05', employmentType: 'employee', employmentStatus: 'active', departmentId: DEPT },
  loginEmail: 'Ana.Lopez@Acme.example',
  password: PW,
  clientRequestId: REQ,
  access: [{ applicationId: 5, roleId: 21 }, { applicationId: 4, roleId: 30 }],
}
const VALID_ADD = { employeeId: EMP, loginEmail: 'Nolan@Acme.example', password: PW, access: [{ applicationId: 5, roleId: 21 }] }
const AUTHORIZED: Script = { 'auth.getUser': CALLER, 'rpc:fn_can_provision_employee_login': { data: true } }
const HAPPY: Script = { ...AUTHORIZED, 'auth.admin.createUser': { data: { user: { id: 'auth-ana' } } }, 'rpc:fn_provision_employee': { data: { employee_id: 'emp-9', employee_number: 'EMP-000009', login_mode: 'new', roles_granted: 2 } } }

async function run(script: Script, body: unknown = VALID) {
  const f: Fake = fake(script)
  mocked.createClient = f.createClient
  const handler = await loadHandler(() => import('./index'))
  const res = await handler(post(body))
  return { f, res, text: await res.text() }
}
type Login = { mode: string; auth_user_id: string; login_email: string; request_id: string }
type Payload = { employee?: Record<string, unknown>; employee_id?: string; login: Login; access: { application_id: number; role_id: number }[]; client_request_id?: string; personal?: Record<string, unknown>; contacts?: Record<string, unknown>[]; addresses?: Record<string, unknown>[] }
type MintAttrs = { email: string; password: string; email_confirm: boolean; app_metadata: { must_change_password: boolean; provisioning: { purpose: string; caller: string; request_id: string; created_at: string } } }
const payloadOf = (f: Fake) => (f.payloads['caller:rpc:fn_provision_employee'] as { p_payload: Payload }).p_payload
const mintOf = (f: Fake) => f.payloads['admin:auth.admin.createUser'] as MintAttrs
/** Nothing else may touch the account after it is created: no later password write, no email, no second Auth call. */
const noSecondAuthWrite = (f: Fake) => {
  expect(f.calls).not.toContain('admin:auth.admin.updateUserById')
  expect(f.clientCalls('anon')).toEqual([])
}

describe('provision-employee (new login)', () => {
  beforeEach(() => vi.unstubAllGlobals())

  it('rejects an unauthorized caller with ZERO service-role calls -- nothing is minted', async () => {
    const { f, res } = await run({ 'auth.getUser': CALLER, 'rpc:fn_can_provision_employee_login': { data: false } })
    expect(res.status).toBe(403)
    expect(f.clientCalls('admin')).toEqual([])
  })

  it('asks the login pre-flight on the caller client, in the wfo schema, before any service-role call', async () => {
    const { f } = await run(HAPPY)
    expect(f.schemas['fn_can_provision_employee_login']).toBe('wfo')
    expect(f.schemas['fn_provision_employee']).toBe('wfo')
    expect(f.calls.findIndex((c) => c.startsWith('admin:'))).toBeGreaterThan(f.calls.indexOf('caller:rpc:fn_can_provision_employee_login'))
  })

  it('FAILS CLOSED against a database that predates migration 270000: 503, zero service-role calls, no RPC -- it never mints against the old RPC', async () => {
    for (const error of [
      { message: 'Could not find the function wfo.fn_can_provision_employee_login without parameters in the schema cache' },
      { message: 'boom', code: 'PGRST202' } as { message: string },
      { message: 'boom', code: '42883' } as { message: string },
    ]) {
      const { f, res, text } = await run({ ...AUTHORIZED, 'rpc:fn_can_provision_employee_login': { error } })
      expect(res.status).toBe(503)
      expect(JSON.parse(text).error).toMatch(/database upgrade has not been applied/)
      expect(f.clientCalls('admin')).toEqual([])
      expect(f.calls).not.toContain('caller:rpc:fn_provision_employee')
    }
    const other = await run({ ...AUTHORIZED, 'rpc:fn_can_provision_employee_login': { error: { message: 'permission denied' } } })
    expect(other.res.status).toBe(503)
    expect(JSON.parse(other.text).error).toBe('Authorization could not be checked. Try again.')
    expect(other.f.clientCalls('admin')).toEqual([])
  })

  describe('PROV-02: G1 -- one Auth Admin call, then one transaction', () => {
    it('creates the account in ONE call with the typed password, must_change_password and the provenance stamp -- never a random secret, never a later update', async () => {
      const { f, res, text } = await run(HAPPY)
      expect(res.status).toBe(200)
      expect(f.calls.filter((c) => c === 'admin:auth.admin.createUser')).toHaveLength(1)
      const attrs = mintOf(f)
      expect(attrs.password).toBe(PW)
      expect(attrs.password).not.toMatch(/^[0-9a-f]{64}$/)
      expect(attrs.email).toBe('ana.lopez@acme.example')
      expect(attrs.email_confirm).toBe(true)
      expect(attrs.app_metadata.must_change_password).toBe(true)
      noSecondAuthWrite(f)
      expect(JSON.parse(text)).toMatchObject({ success: true, employee_id: 'emp-9', employee_number: 'EMP-000009', roles_granted: 2 })
      expect(JSON.parse(text)).not.toHaveProperty('loginSetup')
      expect(JSON.parse(text)).not.toHaveProperty('passwordNotApplied')
      expect(text).not.toContain(PW)
    })

    it('runs in order: pre-flight, replay lookup, ONE createUser, ONE RPC -- and never reads admin.app_user', async () => {
      const { f } = await run(HAPPY)
      expect(f.calls).toEqual([
        'caller:auth.getUser',
        'caller:rpc:fn_can_provision_employee_login',
        'caller:rpc:fn_employee_by_request',
        'admin:auth.admin.createUser',
        'caller:rpc:fn_provision_employee',
      ])
    })

    it('REQUIRES a password: absent, empty, weak or non-string is refused before ANY service-role call, and is never echoed', async () => {
      for (const weak of [undefined, null, '', 'ab1', 'nodigitshere-abc', '123456', 12345678901234]) {
        const { f, res, text } = await run(HAPPY, { ...VALID, password: weak })
        expect(res.status).toBe(400)
        expect(JSON.parse(text).error).toBe('Use at least 6 characters including a letter and a number.')
        expect(f.clientCalls('admin')).toEqual([])
        expect(f.calls).not.toContain('caller:rpc:fn_provision_employee')
        if (typeof weak === 'string' && weak) expect(text).not.toContain(weak)
      }
    })

    it('rolls back at EVERY failure point: whatever the transaction refuses, the account it minted is deleted, nothing later runs, and database text reaches ONLY the administrator-facing `detail`, for an unrecognised failure', async () => {
      const failures: [string, string, number][] = [
        ['pre-check (an application or role that cannot be assigned)', 'Role 21 cannot be assigned for application 5 in this organization. (SQLSTATE 42501)', 400],
        ['employee step (after the profile and membership were written)', 'Unsupported employee type. (wfo_employee_pkey)', 400],
        ['credential gate (after profile, membership, employee and roles)', 'You cannot create this login: its access would equal or exceed your own, or you may not manage users in this organization.', 403],
        ['provenance (the identity was not created for this request)', 'That login identity was not created for this request.', 400],
        ['anything else', 'duplicate key value violates unique constraint "wfo_employee_auth_user_id_key" Key (organization_id, auth_user_id)=(7, abc)', 400],
      ]
      for (const [where, message, status] of failures) {
        const { f, res, text } = await run({ ...HAPPY, 'rpc:fn_provision_employee': { error: { message } } })
        expect(res.status, where).toBe(status)
        expect(f.calls.filter((c) => c === 'admin:auth.admin.deleteUser'), where).toHaveLength(1)
        expect(f.payloads['admin:auth.admin.deleteUser'], where).toBe('auth-ana')
        expect(f.calls.indexOf('admin:auth.admin.deleteUser'), where).toBeGreaterThan(f.calls.indexOf('caller:rpc:fn_provision_employee'))
        noSecondAuthWrite(f)
        const body = JSON.parse(text) as { error: string; correlation_id: string; detail?: { code: string | null; message: string } }
        // The sentence the user reads NEVER carries database text. An administrator gets the database's own reason ONLY in `detail`, and ONLY for a failure the function does not recognise.
        expect(body.error, where).not.toMatch(/constraint|abc|wfo_employee|SQLSTATE|pkey/)
        // RULE: `detail` accompanies the generic 'Nothing was saved' sentence (a failure the ALLOWED list does not recognise) and ONLY that; a recognised failure already has its own clear sentence.
        if (/Nothing was saved/.test(body.error)) expect(body.detail?.message, where).toBe(message.slice(0, 300))
        else expect(body.detail, where).toBeUndefined()
        expect(text, where).not.toMatch(/auth-ana|password/i)                                 // no identity id and no password ever escape, detail or not
        expect(body.correlation_id, where).toMatch(UUID)
      }
    })

    it('a refusal by the credential gate reaches the administrator as a clear 403 -- and is still rolled back', async () => {
      const { f, res, text } = await run({ ...HAPPY, 'rpc:fn_provision_employee': { error: { message: 'You cannot create this login: its access would equal or exceed your own, or you may not manage users in this organization.' } } })
      expect(res.status).toBe(403)
      expect(JSON.parse(text).error).toMatch(/cannot create this login/)
      expect(f.payloads['admin:auth.admin.deleteUser']).toBe('auth-ana')
    })

    it('when cleanup also fails, escalates (500) without ever returning the dangling identity id -- it is logged as orphaned', async () => {
      const log = vi.spyOn(console, 'error').mockImplementation(() => undefined)
      const { res, text } = await run({ ...HAPPY, 'rpc:fn_provision_employee': { error: { message: 'x' } }, 'auth.admin.deleteUser': { error: { message: 'nope' } } })
      expect(res.status).toBe(500)
      expect(text).not.toContain('auth-ana')
      expect(log.mock.calls.some(([line]) => String(line).includes('"orphanedAuthUserId":"auth-ana"'))).toBe(true)
      log.mockRestore()
    })
  })

  describe('PROV-03: G2 -- the provenance stamp', () => {
    it("stamps the account with purpose, the CALLER's Auth UUID, a request id and a creation time", async () => {
      const { f } = await run(HAPPY)
      const stamp = mintOf(f).app_metadata.provisioning
      expect(stamp.purpose).toBe('employee-login')
      expect(stamp.caller).toBe(CALLER.data.user.id)
      expect(stamp.request_id).toMatch(UUID)
      expect(Math.abs(Date.now() - Date.parse(stamp.created_at))).toBeLessThan(5000)
    })

    it('the request id the RPC verifies is the SAME one that was stamped, and it is the correlation id of a failure', async () => {
      const { f } = await run(HAPPY)
      expect(payloadOf(f).login.request_id).toBe(mintOf(f).app_metadata.provisioning.request_id)
      const failed = await run({ ...HAPPY, 'rpc:fn_provision_employee': { error: { message: 'x' } } })
      expect(JSON.parse(failed.text).correlation_id).toBe(mintOf(failed.f).app_metadata.provisioning.request_id)
    })

    it('never takes identity or provenance from the BROWSER: a body carrying its own stamp, caller or request id is ignored', async () => {
      const { f } = await run(HAPPY, { ...VALID, provisioning: { caller: 'someone-else', request_id: 'mine' }, requestId: 'mine', app_metadata: { provisioning: { caller: 'x' } }, callerId: 'x' })
      const stamp = mintOf(f).app_metadata.provisioning
      expect(stamp.caller).toBe(CALLER.data.user.id)
      expect(stamp.request_id).not.toBe('mine')
      expect(JSON.stringify(f.payloads['caller:rpc:fn_provision_employee'])).not.toMatch(/someone-else|"mine"/)
    })

    it('a fresh request id every call', async () => {
      const a = await run(HAPPY)
      const b = await run(HAPPY)
      expect(mintOf(a.f).app_metadata.provisioning.request_id).not.toBe(mintOf(b.f).app_metadata.provisioning.request_id)
    })
  })

  it('sends the employee keyed by the Auth UUID, the requested roles, and NO organization and NO legacy id', async () => {
    const { f } = await run(HAPPY)
    const p = payloadOf(f)
    expect(p.login).toEqual({ mode: 'new', auth_user_id: 'auth-ana', login_email: 'ana.lopez@acme.example', request_id: expect.stringMatching(UUID) })
    expect(p.access).toEqual([{ application_id: 5, role_id: 21 }, { application_id: 4, role_id: 30 }])
    expect(p.employee).toMatchObject({ first_name: 'Ana', last_name: 'Lopez', work_email: 'ana@acme.example', department_id: DEPT, hire_date: '2026-10-05' })
    expect(p).not.toHaveProperty('employee_id')
    expect(p.employee).not.toHaveProperty('work_location')                    // the legacy text is retired
    const raw = JSON.stringify(f.payloads['caller:rpc:fn_provision_employee'])
    expect(raw).not.toMatch(/organization_id|app_user_id|"user_id"/)
    expect(raw).not.toContain(PW)                                             // the password goes to Auth, never to the RPC
  })

  it('a STALE client that still sends the free-text workLocation has it dropped -- only the reference is forwarded', async () => {
    const { f } = await run(HAPPY, { ...VALID, employee: { ...VALID.employee, workLocation: 'Remote', workLocationId: '99999999-2222-4333-8444-555555555555' } })
    const sent = payloadOf(f).employee!
    expect(sent).not.toHaveProperty('work_location')
    expect(JSON.stringify(sent)).not.toContain('Remote')
    expect(sent).toMatchObject({ work_location_id: '99999999-2222-4333-8444-555555555555' })
  })

  it('forwards a work location reference to the RPC, and validates it is a uuid before any service-role call', async () => {
    const LOC = '99999999-2222-4333-8444-555555555555'
    const { f } = await run(HAPPY, { ...VALID, employee: { ...VALID.employee, workLocationId: LOC } })
    expect(payloadOf(f).employee).toMatchObject({ work_location_id: LOC })
    const bad = await run(AUTHORIZED, { ...VALID, employee: { ...VALID.employee, workLocationId: 'HQ' } })
    expect(bad.res.status).toBe(400)
    expect(bad.f.clientCalls('admin')).toEqual([])
  })

  it('passes through only allow-listed facts (organization isolation messages)', async () => {
    const notProvisioned = await run({ ...HAPPY, 'rpc:fn_provision_employee': { error: { message: 'Application 6 is not provisioned to this organization.' } } })
    expect(JSON.parse(notProvisioned.text).error).toMatch(/not provisioned to this organization/)
    const foreignDept = await run({ ...HAPPY, 'rpc:fn_provision_employee': { error: { message: 'Department 1111 does not belong to organization 7.' } } })
    expect(JSON.parse(foreignDept.text).error).toMatch(/not available in this organization/)
    expect(foreignDept.text).not.toContain('1111')
  })

  it('handles a duplicate email from Auth without leaking whether the account exists', async () => {
    const dupAuth = await run({ ...AUTHORIZED, 'auth.admin.createUser': { error: { message: 'A user with this email address has already been registered' } } })
    expect(dupAuth.res.status).toBe(409)
    expect(JSON.parse(dupAuth.text).error).toBe('That email address cannot be used for a new login.')
    expect(dupAuth.text).not.toContain('acme.example')
  })

  it('has NO admin.app_user dependency in the Edge path', async () => {
    const { f } = await run(HAPPY)
    expect(f.calls.some((c) => c.includes('from:app_user'))).toBe(false)
    expect(f.calls).not.toContain('admin:from:user_activation_event.insert')   // audited inside the transaction now
    expect(f.calls).not.toContain('caller:rpc:fn_caller_user_id')
    expect(f.calls).not.toContain('caller:rpc:fn_can_reset_user_credentials')
  })

  it('validates input without touching the service role', async () => {
    const bad = (patch: Record<string, unknown>) => ({ ...VALID, employee: { ...VALID.employee, ...patch } })
    for (const body of [
      { ...VALID, loginEmail: 'nope' }, bad({ firstName: '' }), bad({ hireDate: 'tomorrow' }), bad({ employmentType: 'wizard' }), bad({ departmentId: 'not-a-uuid' }),
      { ...VALID, access: [{ applicationId: 0, roleId: 1 }] },
    ]) {
      const { f, res } = await run(AUTHORIZED, body)
      expect(res.status).toBe(400)
      expect(f.clientCalls('admin')).toEqual([])
    }
  })

  describe('PROV-02: G3 -- Add Login to an EXISTING employee', () => {
    const HAPPY_ADD: Script = { ...HAPPY, 'rpc:fn_provision_employee': { data: { employee_id: EMP, employee_number: 'EMP-000004', login_mode: 'add', auth_user_id: 'auth-ana', roles_granted: 1 } } }

    it('mints the account exactly as a create does, then links it to THAT employee: employee_id, mode add, and NO employee details', async () => {
      const { f, res, text } = await run(HAPPY_ADD, VALID_ADD)
      expect(res.status).toBe(200)
      expect(JSON.parse(text)).toMatchObject({ success: true, employee_id: EMP, login_mode: 'add' })
      const p = payloadOf(f)
      expect(p.employee_id).toBe(EMP)
      expect(p).not.toHaveProperty('employee')                                  // no second employee record can be described
      expect(p.login).toEqual({ mode: 'add', auth_user_id: 'auth-ana', login_email: 'nolan@acme.example', request_id: expect.stringMatching(UUID) })
      expect(p.access).toEqual([{ application_id: 5, role_id: 21 }])
      expect(JSON.stringify(f.payloads['caller:rpc:fn_provision_employee'])).not.toMatch(/organization_id|app_user_id|"user_id"|Sturdy/)
    })

    it('uses the same single-call mint, provenance stamp and pre-flight -- and the same order', async () => {
      const { f } = await run(HAPPY_ADD, VALID_ADD)
      expect(f.calls).toEqual(['caller:auth.getUser', 'caller:rpc:fn_can_provision_employee_login', 'admin:auth.admin.createUser', 'caller:rpc:fn_provision_employee'])
      const attrs = mintOf(f)
      expect(attrs.password).toBe(PW)
      expect(attrs.app_metadata).toMatchObject({ must_change_password: true, provisioning: { purpose: 'employee-login', caller: CALLER.data.user.id } })
      expect(payloadOf(f).login.request_id).toBe(attrs.app_metadata.provisioning.request_id)
      noSecondAuthWrite(f)
    })

    it('needs none of the employee fields, and IGNORES employee details if a client sends them: it cannot create a second employee', async () => {
      const { f, res } = await run(HAPPY_ADD, { ...VALID_ADD, employee: VALID.employee })
      expect(res.status).toBe(200)
      expect(payloadOf(f)).not.toHaveProperty('employee')
      expect(JSON.stringify(f.payloads['caller:rpc:fn_provision_employee'])).not.toContain('Lopez')
    })

    it('refuses a bad request before ANY service-role call: employee id not a uuid, login email invalid, weak or missing password, bad access', async () => {
      for (const body of [
        { ...VALID_ADD, employeeId: 'not-a-uuid' }, { ...VALID_ADD, employeeId: 12 }, { ...VALID_ADD, loginEmail: 'nope' },
        { ...VALID_ADD, password: 'ab1' }, { ...VALID_ADD, password: undefined }, { ...VALID_ADD, access: [{ applicationId: 0, roleId: 1 }] },
      ]) {
        const { f, res } = await run(HAPPY_ADD, body)
        expect(res.status).toBe(400)
        expect(f.clientCalls('admin')).toEqual([])
        expect(f.calls).not.toContain('caller:rpc:fn_provision_employee')
      }
    })

    it('rejects an unauthorized caller with ZERO service-role calls, and fails closed on a database without 270000', async () => {
      const denied = await run({ ...AUTHORIZED, 'rpc:fn_can_provision_employee_login': { data: false } }, VALID_ADD)
      expect(denied.res.status).toBe(403)
      expect(denied.f.clientCalls('admin')).toEqual([])
      const old = await run({ ...AUTHORIZED, 'rpc:fn_can_provision_employee_login': { error: { message: 'x', code: 'PGRST202' } as { message: string } } }, VALID_ADD)
      expect(old.res.status).toBe(503)
      expect(old.f.clientCalls('admin')).toEqual([])
    })

    it('rolls back at every failure point exactly as a create does -- the minted account is deleted and the employee record is not touched by this function', async () => {
      const failures: [string, string, number, RegExp][] = [
        ["another organization's employee, or none", 'Employee not found in this organization.', 404, /not found in this organization/],
        ['already has a login', 'That employee already has a login.', 409, /already has a login/],
        ['terminated', 'A terminated employee cannot be given a login.', 409, /terminated employee cannot be given a login/],
        ['credential gate', 'You cannot create this login: its access would equal or exceed your own, or you may not manage users in this organization.', 403, /cannot create this login/],
        ['provenance', 'That login identity was not created for this request.', 400, /Nothing was saved/],
        ['role or application', 'Application 6 is not provisioned to this organization.', 400, /not provisioned/],
      ]
      for (const [where, message, status, pattern] of failures) {
        const { f, res, text } = await run({ ...HAPPY_ADD, 'rpc:fn_provision_employee': { error: { message } } }, VALID_ADD)
        expect(res.status, where).toBe(status)
        expect(JSON.parse(text).error, where).toMatch(pattern)
        expect(f.payloads['admin:auth.admin.deleteUser'], where).toBe('auth-ana')
        expect(f.calls.filter((c) => c.startsWith('admin:from:wfo_employee')), where).toEqual([])   // the employee row is only ever changed inside the RPC
        noSecondAuthWrite(f)
        expect(JSON.parse(text).correlation_id, where).toBe(mintOf(f).app_metadata.provisioning.request_id)
      }
    })

    it('handles an Auth duplicate safely for Add Login too', async () => {
      const dup = await run({ ...AUTHORIZED, 'auth.admin.createUser': { error: { message: 'A user with this email address has already been registered' } } }, VALID_ADD)
      expect(dup.res.status).toBe(409)
      expect(dup.text).not.toContain('nolan@acme.example')
      expect(dup.f.calls.some((c) => c.includes('from:app_user'))).toBe(false)
    })
  })
})

describe('provision-employee -- replay safety, personal / contact / address, role authority, and the password-change guard (migration 300000)', () => {
  beforeEach(() => vi.unstubAllGlobals())
  const REPLAYED = { employee_id: 'emp-9', employee_number: 'EMP-000009', login_mode: 'new', auth_user_id: 'auth-old', roles_granted: 0, replayed: true }

  it('PROV-08: REQUIRES a client request id for a create: absent or not a uuid is refused before ANY service-role call', async () => {
    for (const bad of [undefined, null, '', 'not-a-uuid', 12]) {
      const { f, res } = await run(HAPPY, { ...VALID, clientRequestId: bad })
      expect(res.status).toBe(400)
      expect(f.clientCalls('admin')).toEqual([])
      expect(f.calls).not.toContain('caller:rpc:fn_provision_employee')
    }
  })

  it('PROV-08: a REPLAY returns the employee that request already created and mints NOTHING: no createUser and no provisioning RPC', async () => {
    const { f, res, text } = await run({ ...HAPPY, 'rpc:fn_employee_by_request': { data: REPLAYED } })
    expect(res.status).toBe(200)
    expect(JSON.parse(text)).toMatchObject({ success: true, employee_id: 'emp-9', replayed: true })
    expect(f.payloads['caller:rpc:fn_employee_by_request']).toEqual({ p_client_request_id: REQ })
    expect(f.clientCalls('admin')).toEqual([])
    expect(f.calls).not.toContain('caller:rpc:fn_provision_employee')
    expect(text).not.toContain(PW)
  })

  it('FAILS CLOSED against a database without 300000 (no replay lookup): 503, zero service-role calls -- personal / contact / address data can never be silently dropped by an older RPC', async () => {
    for (const error of [{ message: 'Could not find the function wfo.fn_employee_by_request(p_client_request_id) in the schema cache' }, { message: 'x', code: 'PGRST202' } as { message: string }]) {
      const { f, res, text } = await run({ ...HAPPY, 'rpc:fn_employee_by_request': { error } })
      expect(res.status).toBe(503)
      expect(JSON.parse(text).error).toMatch(/database upgrade has not been applied/)
      expect(f.clientCalls('admin')).toEqual([])
      expect(f.calls).not.toContain('caller:rpc:fn_provision_employee')
    }
    const other = await run({ ...HAPPY, 'rpc:fn_employee_by_request': { error: { message: 'permission denied' } } })
    expect(other.res.status).toBe(503)
    expect(other.f.clientCalls('admin')).toEqual([])
  })

  it('Add Login needs neither: it has no client request id and does not call the replay lookup', async () => {
    const { f, res } = await run({ ...HAPPY, 'rpc:fn_provision_employee': { data: { employee_id: EMP, employee_number: 'EMP-000004', login_mode: 'add', auth_user_id: 'auth-ana', roles_granted: 1 } } }, VALID_ADD)
    expect(res.status).toBe(200)
    expect(f.calls).not.toContain('caller:rpc:fn_employee_by_request')
    expect(payloadOf(f)).not.toHaveProperty('client_request_id')
    expect(payloadOf(f)).not.toHaveProperty('personal')
  })

  it('forwards the request id and the personal / contact / address details, in snake_case, in the SAME single RPC call', async () => {
    const body = {
      ...VALID,
      personal: { dateOfBirth: '1990-04-12', gender: 'female', maritalStatus: 'single', nationality: 'IN', personalEmail: 'ana.p@example.test', personalPhone: '+91 555 0100' },
      contacts: [{ contactValue: '+91 555 0101' }],
      addresses: [{ addressLine1: '12 Park Road', addressLine2: 'Flat 4', cityName: 'Pune', postalCode: '411001' }],
    }
    const { f } = await run(HAPPY, body)
    const p = payloadOf(f)
    expect(p.client_request_id).toBe(REQ)
    expect(p.personal).toEqual({ date_of_birth: '1990-04-12', gender: 'female', marital_status: 'single', nationality: 'IN', personal_email: 'ana.p@example.test', personal_phone: '+91 555 0100' })
    expect(p.contacts).toEqual([{ contact_value: '+91 555 0101' }])
    expect(p.addresses).toEqual([{ address_line1: '12 Park Road', address_line2: 'Flat 4', city_name: 'Pune', postal_code: '411001' }])
    expect(f.calls.filter((c) => c === 'caller:rpc:fn_provision_employee')).toHaveLength(1)
    expect(JSON.stringify(f.payloads['caller:rpc:fn_provision_employee'])).not.toMatch(/organization_id|app_user_id|"user_id"|"employee_id"/)
  })

  it('blank contact and address blocks are not forwarded (nothing to record), while a PARTLY filled address is forwarded so the RPC can refuse it', async () => {
    const blank = await run(HAPPY, { ...VALID, contacts: [{ contactValue: '  ' }], addresses: [{ addressLine1: '', cityName: '', postalCode: '' }], personal: {} })
    expect(payloadOf(blank.f).contacts).toEqual([])
    expect(payloadOf(blank.f).addresses).toEqual([])
    expect(Object.values(payloadOf(blank.f).personal!).every((v) => v === null)).toBe(true)
    const placed = await run(HAPPY, { ...VALID, addresses: [{ addressLine1: '9 Main St', cityName: 'Austin', postalCode: '78701', countryId: 1, stateId: 44 }] })
    expect(payloadOf(placed.f).addresses).toEqual([{ address_line1: '9 Main St', address_line2: null, city_name: 'Austin', postal_code: '78701', country_id: 1 }])
    const partial = await run(HAPPY, { ...VALID, addresses: [{ addressLine1: '1 Road' }] })
    expect(payloadOf(partial.f).addresses).toEqual([{ address_line1: '1 Road', address_line2: null, city_name: '', postal_code: null }])
  })

  it('refuses malformed details before ANY service-role call: non-string values, non-lists, more than five entries', async () => {
    for (const patch of [
      { personal: { gender: 5 } }, { personal: 'x' }, { personal: [] }, { contacts: 'x' }, { contacts: [1] }, { addresses: [null] }, { addresses: [{ cityName: 3 }] }, { addresses: [{ countryId: 'US' }] }, { addresses: [{ countryId: -1 }] },
      { contacts: Array.from({ length: 6 }, () => ({ contactValue: '1' })) },
    ]) {
      const { f, res } = await run(AUTHORIZED, { ...VALID, ...patch })
      expect(res.status, JSON.stringify(patch).slice(0, 40)).toBe(400)
      expect(f.clientCalls('admin')).toEqual([])
    }
  })

  it('maps the new refusals to clear, non-leaking answers -- and each is rolled back (the minted account is deleted)', async () => {
    const cases: [string, number, RegExp][] = [
      ['Role 12 is beyond your own authority and cannot be granted. (42501)', 403, /beyond your own authority/],
      ['This request was already processed.', 409, /already processed/],
      ['An address needs a first line and a city.', 400, /personal, contact or address details/],
      ['Date of birth is not valid.', 400, /personal, contact or address details/],
      ['You are not authorized to record personal information in this organization.', 400, /personal, contact or address details/],
      // 300000: the vocabulary follows the live CHECK constraints (PHONE / MOBILE|HOME|OTHER, HOME, NOT NULL country)
      ['A phone number may contain only digits, spaces and + ( ) . - and must have 5 to 20 digits.', 400, /personal, contact or address details/],
      ['A phone contact must be mobile, home or other.', 400, /personal, contact or address details/],
      ['That phone number is already recorded.', 400, /personal, contact or address details/],
      ['An address needs an active country.', 400, /personal, contact or address details/],
      ['Only a phone contact can be recorded here.', 400, /personal, contact or address details/],
    ]
    for (const [message, status, pattern] of cases) {
      const { f, res, text } = await run({ ...HAPPY, 'rpc:fn_provision_employee': { error: { message } } })
      expect(res.status, message).toBe(status)
      expect(JSON.parse(text).error, message).toMatch(pattern)
      expect(f.payloads['admin:auth.admin.deleteUser'], message).toBe('auth-ana')
      expect(text, message).not.toMatch(/SQLSTATE|42501|Role 12/)
    }
  })

  describe('AUTH-06 / LOGIN-06: a session that must still change its temporary password', () => {
    const FLAGGED = { data: { user: { ...CALLER.data.user, app_metadata: { must_change_password: true } } } }

    it('is refused (403) for a create, with ZERO service-role calls and no database call at all', async () => {
      const { f, res, text } = await run({ ...HAPPY, 'auth.getUser': FLAGGED })
      expect(res.status).toBe(403)
      expect(JSON.parse(text).error).toMatch(/change your temporary password/)
      expect(f.clientCalls('admin')).toEqual([])
      expect(f.calls).toEqual(['caller:auth.getUser'])
    })

    it('...and for Add Login', async () => {
      const { f, res } = await run({ ...HAPPY, 'auth.getUser': FLAGGED }, VALID_ADD)
      expect(res.status).toBe(403)
      expect(f.calls).toEqual(['caller:auth.getUser'])
    })

    it('only app_metadata counts: a flag in user_metadata (which the user can edit) does not refuse a request, and a false flag does not either', async () => {
      const spoof = { data: { user: { ...CALLER.data.user, user_metadata: { must_change_password: true }, app_metadata: { must_change_password: false } } } }
      const { res } = await run({ ...HAPPY, 'auth.getUser': spoof })
      expect(res.status).toBe(200)
    })
  })
})
