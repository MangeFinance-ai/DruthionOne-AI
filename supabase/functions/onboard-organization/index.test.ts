// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { CALLER, fake, loadHandler, post, type Fake, type Script } from '../_test-support/fake-supabase'

const mocked = vi.hoisted(() => ({ createClient: (() => undefined) as unknown as Fake['createClient'] }))
vi.mock('https://esm.sh/@supabase/supabase-js@2.57.4', () => ({ createClient: (...a: Parameters<Fake['createClient']>) => mocked.createClient(...a) }))

const PW = 'Sturdy-Pass-2026'
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const VALID = {
  parentOrganizationId: 5, organizationCode: 'acme', organizationName: 'Acme', countryId: 1, stateId: 2, cityId: 3, applicationIds: [4, 5],
  adminEmail: 'Founder@Acme.example', adminDisplayName: 'Founder One', adminFirstName: 'Fay', adminLastName: 'Founder',
  adminMiddleName: 'M', adminPreferredName: 'Fay', adminWorkEmail: 'fay@acme.example', adminTitle: 'Chief of Staff',
  adminEmploymentType: 'employee', adminEmploymentStatus: 'active', adminHireDate: '2026-10-01',
  adminPassword: PW,
}
const AUTHORIZED: Script = { 'auth.getUser': CALLER, 'rpc:fn_can_create_organization': { data: true } }
const RESULT = {
  organization_id: 40, employee_id: 'emp-1', employee_number: 'EMP-000001', applications: [{ application_code: 'ROOT', route: '/admin' }], resumed: false,
  workforce_provisioned: true, global_roles_enabled: [], company_roles: [], effective_interface_count: 3, administrator_sees_employees: true,
}
const HAPPY: Script = { ...AUTHORIZED, 'auth.admin.createUser': { data: { user: { id: 'auth-new' } } }, 'rpc:fn_complete_organization_setup': { data: RESULT } }

async function run(script: Script, body: unknown = VALID) {
  const f: Fake = fake(script)
  mocked.createClient = f.createClient
  const handler = await loadHandler(() => import('./index'))
  const res = await handler(post(body))
  return { f, res, text: await res.text() }
}
type Payload = {
  organization: Record<string, unknown>; application_ids: number[]; require_workforce: boolean
  access: { global_role_ids: number[]; company_roles: Record<string, unknown>[] }
  admin: { auth_user_id: string; login_email: string; request_id: string; employee: Record<string, unknown>; personal: Record<string, unknown>; contacts: unknown[]; addresses: unknown[] }
}
type MintAttrs = { email: string; password: string; email_confirm: boolean; app_metadata: { must_change_password: boolean; provisioning: { purpose: string; caller: string; request_id: string; created_at: string } } }
const payloadOf = (f: Fake) => (f.payloads['caller:rpc:fn_complete_organization_setup'] as { p_payload: Payload }).p_payload
const mintOf = (f: Fake) => f.payloads['admin:auth.admin.createUser'] as MintAttrs

describe('onboard-organization', () => {
  beforeEach(() => vi.unstubAllGlobals())

  it('rejects an unauthorized caller with ZERO service-role calls', async () => {
    const { f, res } = await run({ 'auth.getUser': CALLER, 'rpc:fn_can_create_organization': { data: false } })
    expect(res.status).toBe(403)
    expect(f.clientCalls('admin')).toEqual([])
  })

  it('authorizes against the requested PARENT with fn_can_create_organization, before any service-role call', async () => {
    const { f } = await run(HAPPY)
    expect(f.payloads['caller:rpc:fn_can_create_organization']).toEqual({ p_parent_organization_id: 5 })
    expect(f.calls.findIndex((c) => c.startsWith('admin:'))).toBeGreaterThan(f.calls.indexOf('caller:rpc:fn_can_create_organization'))
  })

  it('REQUIRES a password: absent, empty, weak or non-string is refused before ANY write, authorization check or service-role call, and is never echoed', async () => {
    for (const weak of [undefined, null, '', 'ab1', 'nodigitshere-abc', '123456', 12345678901234]) {
      const { f, res, text } = await run(AUTHORIZED, { ...VALID, adminPassword: weak })
      expect(res.status).toBe(400)
      expect(JSON.parse(text).error).toBe('Use at least 6 characters including a letter and a number.')
      expect(f.calls).not.toContain('caller:rpc:fn_can_create_organization')
      expect(f.clientCalls('admin')).toEqual([])
      if (typeof weak === 'string' && weak) expect(text).not.toContain(weak)
    }
  })

  it('creates the account WITH the typed password, must_change_password and a provenance stamp -- in ONE Auth Admin call', async () => {
    const { f, res, text } = await run(HAPPY)
    expect(res.status).toBe(200)
    const mint = mintOf(f)
    expect(mint.email).toBe('founder@acme.example')
    expect(mint.password).toBe(PW)
    expect(mint.app_metadata).toMatchObject({ must_change_password: true, provisioning: { purpose: 'employee-login', caller: CALLER.data.user.id } })
    expect(mint.app_metadata.provisioning.request_id).toMatch(UUID)
    expect(mint.app_metadata.provisioning.created_at).toBeTruthy()
    expect(text).not.toContain(PW)
    expect(JSON.stringify(mint)).toContain(mint.app_metadata.provisioning.request_id) // sanity: the stamp is actually in the minted payload
  })

  it('runs in order: authorize, ONE createUser, ONE RPC -- and the RPC receives the SAME request id the account was stamped with', async () => {
    const { f } = await run(HAPPY)
    const authorize = f.calls.indexOf('caller:rpc:fn_can_create_organization')
    const create = f.calls.indexOf('admin:auth.admin.createUser')
    const setup = f.calls.indexOf('caller:rpc:fn_complete_organization_setup')
    expect(authorize).toBeGreaterThan(-1)
    expect(authorize).toBeLessThan(create)
    expect(create).toBeLessThan(setup)
    expect(f.calls.filter((c) => c === 'admin:auth.admin.createUser')).toHaveLength(1)
    expect(f.calls.filter((c) => c === 'caller:rpc:fn_complete_organization_setup')).toHaveLength(1)
    expect(payloadOf(f).admin.request_id).toBe(mintOf(f).app_metadata.provisioning.request_id)
  })

  it('a fresh request id every call', async () => {
    const a = await run(HAPPY)
    const b = await run(HAPPY)
    expect(mintOf(a.f).app_metadata.provisioning.request_id).not.toBe(mintOf(b.f).app_metadata.provisioning.request_id)
  })

  it('there is NO password step after the commit any more: no second Auth call, no recovery e-mail, ever', async () => {
    const { f, text } = await run(HAPPY)
    expect(f.calls).not.toContain('admin:auth.admin.updateUserById')
    expect(f.clientCalls('anon')).toEqual([])
    expect(JSON.parse(text)).not.toHaveProperty('adminSetup')
    expect(JSON.parse(text)).not.toHaveProperty('passwordNotApplied')
  })

  it('rolls back at the failure point: the freshly minted account is deleted, and no database text escapes', async () => {
    const { f, res, text } = await run({ ...HAPPY, 'rpc:fn_complete_organization_setup': { error: { message: 'SQLSTATE 42501: you cannot create this login: its access would equal or exceed your own' } } })
    expect(res.status).toBe(403)
    expect(f.payloads['admin:auth.admin.deleteUser']).toBe('auth-new')
    expect(JSON.parse(text).error).toBe('You cannot create this administrator: their access would equal or exceed your own, or you may not manage users in that organization. Nothing was saved.')
    expect(text).not.toMatch(/SQLSTATE|42501/)
  })

  it('when cleanup also fails, escalates (500) without ever returning the dangling identity id -- it is logged as orphaned', async () => {
    const { f, res, text } = await run({ ...HAPPY, 'rpc:fn_complete_organization_setup': { error: { message: 'x' } }, 'auth.admin.deleteUser': { error: { message: 'cannot delete' } } })
    expect(res.status).toBe(500)
    expect(text).not.toContain('auth-new')
    expect(f.payloads['admin:auth.admin.deleteUser']).toBe('auth-new')
  })

  it('NEVER deletes an identity it did not mint -- an Auth "already registered" is refused without createUser success, deleteUser or an RPC', async () => {
    const existing = await run({ ...AUTHORIZED, 'auth.admin.createUser': { error: { message: 'User already registered' } } })
    expect(existing.res.status).toBe(409)
    expect(existing.f.calls).not.toContain('admin:auth.admin.deleteUser')
    expect(existing.f.calls).not.toContain('admin:rpc:fn_complete_organization_setup')
  })

  it('sends the administrator as an EMPLOYEE keyed by the Auth UUID, with the login email distinct from the work email', async () => {
    const { f } = await run(HAPPY)
    const p = payloadOf(f)
    expect(p.admin.auth_user_id).toBe('auth-new')
    expect(p.admin.login_email).toBe('founder@acme.example')
    expect(p.admin.employee).toMatchObject({ first_name: 'Fay', last_name: 'Founder', work_email: 'fay@acme.example', hire_date: '2026-10-01', title: 'Chief of Staff', employment_status: 'active' })
    expect(p.admin.employee).not.toHaveProperty('work_location') // a new organization owns no location record
    expect(JSON.stringify(p)).not.toMatch(/location/i)
    expect(JSON.stringify(p)).not.toMatch(/user_id"\s*:\s*\d/) // no legacy numeric identity anywhere in the payload
  })

  it('always requires Workforce, so the first administrator appears in Workforce Employees at once -- there is no request field that turns this off', async () => {
    const { f } = await run(HAPPY, { ...VALID, applicationIds: [4] })
    expect(payloadOf(f).require_workforce).toBe(true)
  })

  it('forwards the access configuration: global roles as ids, company roles in snake_case with an optional copied-from role', async () => {
    const { f } = await run(HAPPY, {
      ...VALID,
      globalRoleIds: [30],
      companyRoles: [{ applicationId: 5, roleName: 'Payroll Viewer', copyFromRoleId: 21 }, { applicationId: 4, roleName: 'AP Clerk', roleCode: 'AP_CLERK', description: 'Reviews AP' }],
    })
    expect(payloadOf(f).access).toEqual({
      global_role_ids: [30],
      company_roles: [
        { application_id: 5, role_name: 'Payroll Viewer', role_code: null, description: null, copy_from_role_id: 21 },
        { application_id: 4, role_name: 'AP Clerk', role_code: 'AP_CLERK', description: 'Reviews AP', copy_from_role_id: null },
      ],
    })
  })

  it('with no access configuration at all, sends empty lists -- nothing is invented', async () => {
    const { f } = await run(HAPPY)
    expect(payloadOf(f).access).toEqual({ global_role_ids: [], company_roles: [] })
  })

  it('rejects a malformed access configuration before any service-role call', async () => {
    for (const bad of [
      { ...VALID, globalRoleIds: ['x'] }, { ...VALID, globalRoleIds: 'x' },
      { ...VALID, companyRoles: [{ roleName: 'No App' }] }, { ...VALID, companyRoles: [{ applicationId: 5 }] },
      { ...VALID, companyRoles: [{ applicationId: 5, roleName: 'x', roleCode: 'lower case not allowed' }] },
      { ...VALID, companyRoles: [{ applicationId: 5, roleName: 'x', copyFromRoleId: 'x' }] },
    ]) {
      const { f, res, text } = await run(HAPPY, bad)
      expect(res.status, JSON.stringify(bad)).toBe(400)
      expect(JSON.parse(text).error).toBe('The access configuration is not valid: global roles are a list of role ids and company roles need an application and a name.')
      expect(f.clientCalls('admin')).toEqual([])
    }
  })

  it("forwards the administrator's personal, contact and address details, in snake_case, in the SAME RPC call", async () => {
    const { f } = await run(HAPPY, {
      ...VALID,
      adminPersonal: { gender: 'female', nationality: 'IN' },
      adminContacts: [{ contactValue: '+91 555 0100' }],
      adminAddresses: [{ addressLine1: '1 Founder Way', cityName: 'Pune', countryId: 7 }],
    })
    const p = payloadOf(f)
    expect(p.admin.personal).toMatchObject({ gender: 'female', nationality: 'IN' })
    expect(p.admin.contacts).toEqual([{ contact_value: '+91 555 0100' }])
    expect(p.admin.addresses).toEqual([{ address_line1: '1 Founder Way', address_line2: null, city_name: 'Pune', postal_code: null, country_id: 7 }])
  })

  it('blank contact and address blocks are not forwarded (nothing to record), while a PARTLY filled address is forwarded so the RPC can refuse it', async () => {
    const { f } = await run(HAPPY, { ...VALID, adminContacts: [{ contactValue: '' }], adminAddresses: [{ addressLine1: '1 Only Line' }] })
    const p = payloadOf(f)
    expect(p.admin.contacts).toEqual([])
    expect(p.admin.addresses).toEqual([{ address_line1: '1 Only Line', address_line2: null, city_name: '', postal_code: null }])
  })

  it('rejects malformed personal / contact / address details before any service-role call', async () => {
    for (const bad of [
      { ...VALID, adminPersonal: 'x' }, { ...VALID, adminPersonal: { gender: 5 } }, { ...VALID, adminContacts: 'x' }, { ...VALID, adminContacts: [1] },
      { ...VALID, adminAddresses: [null] }, { ...VALID, adminAddresses: [{ cityName: 3 }] }, { ...VALID, adminAddresses: [{ countryId: 'x' }] },
      { ...VALID, adminContacts: Array.from({ length: 6 }, () => ({ contactValue: '1' })) },
    ]) {
      const { f, res } = await run(HAPPY, bad)
      expect(res.status, JSON.stringify(bad).slice(0, 60)).toBe(400)
      expect(f.clientCalls('admin')).toEqual([])
    }
  })

  it('maps the new refusals to clear, non-leaking answers', async () => {
    const cases: [string, number, RegExp][] = [
      ['Role 12 is not an assignable global role for the selected applications.', 400, /not available to organization administrators/],
      ['Company role AP_CLERK is beyond your own authority and cannot be created.', 403, /would carry more access than you hold/],
      ['A role with code AP_CLERK already exists.', 400, /already exists, or the code is not valid/],
      ['That login identity was not created for this request.', 409, /login identity could not be created/],
      ['An address needs a first line and a city.', 400, /personal, contact or address details/],
      ['The administrator cannot read Workforce Employees in the new organization.', 400, /could not be given access to Workforce Employees/],
    ]
    for (const [message, status, pattern] of cases) {
      const { f, res, text } = await run({ ...HAPPY, 'rpc:fn_complete_organization_setup': { error: { message } } })
      expect(res.status, message).toBe(status)
      expect(JSON.parse(text).error, message).toMatch(pattern)
      expect(f.payloads['admin:auth.admin.deleteUser'], message).toBe('auth-new')
      expect(text, message).not.toMatch(/SQLSTATE|42501|AP_CLERK/)
    }
  })

  it('with only the mandatory Administration Hub, sends no extra applications (the SQL adds the hub and Workforce itself)', async () => {
    const { f, res } = await run(HAPPY, { ...VALID, applicationIds: [] })
    expect(res.status).toBe(200)
    expect(payloadOf(f).application_ids).toEqual([])
  })

  it('with several selected applications, forwards exactly those', async () => {
    const { f } = await run(HAPPY, { ...VALID, applicationIds: [4, 5, 6] })
    expect(payloadOf(f).application_ids).toEqual([4, 5, 6])
  })

  it('a REPEAT of a completed setup reads as "email unavailable": there is no profile table to reuse an identity from, and an existing login is never touched', async () => {
    const { f, res } = await run({ ...AUTHORIZED, 'auth.admin.createUser': { error: { message: 'A user with this email address has already been registered' } } })
    expect(res.status).toBe(409)
    expect(f.calls).not.toContain('admin:auth.admin.updateUserById')
    expect(f.calls).not.toContain('admin:auth.admin.deleteUser')
  })

  it('does not enumerate administrator emails: an Auth "already registered" and an RPC "already linked" say the same thing', async () => {
    const dupAuth = await run({ ...AUTHORIZED, 'auth.admin.createUser': { error: { message: 'User already registered' } } })
    const linked = await run({ ...HAPPY, 'rpc:fn_complete_organization_setup': { error: { message: 'That login identity is already linked to an employee.' } } })
    expect(dupAuth.res.status).toBe(409)
    expect(linked.res.status).toBe(409)
    expect(JSON.parse(linked.text).error).toBe(JSON.parse(dupAuth.text).error)
    expect(dupAuth.text + linked.text).not.toContain('acme.example')
  })

  it('passes through only allow-listed facts from a failed setup and returns a correlation_id otherwise', async () => {
    const code = await run({ ...HAPPY, 'rpc:fn_complete_organization_setup': { error: { message: 'Organization code ACME is already in use.' } } })
    expect(JSON.parse(code.text).error).toBe('That organization code is already in use.')
    const other = await run({ ...HAPPY, 'rpc:fn_complete_organization_setup': { error: { message: 'An app user with the email boss@rival.com already exists.' } } })
    expect(other.res.status).toBe(400)
    expect(other.text).not.toContain('rival.com')
    expect(JSON.parse(other.text).correlation_id).toMatch(/^[0-9a-f-]{36}$/)
  })

  it('validates input without touching the service role', async () => {
    for (const bad of [
      { ...VALID, adminEmail: 'nope' }, { ...VALID, organizationCode: ' ' }, { ...VALID, parentOrganizationId: 'x' }, { ...VALID, applicationIds: [1, 'a'] },
      { ...VALID, adminFirstName: '' }, { ...VALID, adminHireDate: '10/01/2026' }, { ...VALID, adminEmploymentType: 'wizard' }, { ...VALID, adminEmploymentStatus: 'terminated' },
    ]) {
      const { f, res } = await run(AUTHORIZED, bad)
      expect(res.status).toBe(400)
      expect(f.clientCalls('admin')).toEqual([])
    }
  })
})
