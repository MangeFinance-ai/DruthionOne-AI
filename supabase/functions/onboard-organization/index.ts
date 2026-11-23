// Organization setup, server side: the first administrator's Supabase Auth identity, and the call to the ONE transactional RPC that does everything else.
//
// ⚠️ THE SPLIT, AND WHY. Postgres cannot create an Auth user; auth.admin.createUser needs the service-role key over HTTP. So:
//
//      LAYER 1 (here)  -- create the administrator's Auth identity, WITH the creator-typed temporary password, must_change_password and a provenance stamp, in ONE
//                         Auth Admin call (or, on a repeat, locate the identity that already exists). If this fails, stop.
//      LAYER 2 (below) -- admin.fn_complete_organization_setup, ONE transaction: the organization, its applications (the Administration Hub is mandatory and
//                         always added; so is Workforce -- `require_workforce`), the access configuration (chosen global roles enabled, company roles created),
//                         the administrator's login profile and ACTIVE PRIMARY membership (Auth UUID keyed), ORG_ADMIN, every selected application's administrator
//                         role with its full interface set, the administrator's Workforce EMPLOYEE (with identity / contact / address details), and -- inside the
//                         transaction -- the creator's AUTHORITY over that login. Any failure rolls all of it back, and this function deletes the account it created.
//      There is NO Layer 3. The old "apply the password after the commit, else send a recovery email" step, and the `passwordNotApplied` outcome, are gone:
//      a setup that reports success has an administrator who can sign in with the password that was typed, and nothing else.
//
// ⚠️ AUTHORIZATION RUNS FIRST, ON THE CALLER'S OWN JWT, BEFORE THE SERVICE-ROLE CLIENT IS EVEN CONSTRUCTED. The oracle is admin.fn_can_create_organization(parent) --
//    the SAME one fn_provision_organization and the Organization Hub's "Create Organization" button use. Layer 2 refusing an unauthorized caller is a cleanup job,
//    not a boundary: by then an Auth identity has been minted with an email the caller chose.
//
// ⚠️ THE PASSWORD IS THE CREATOR'S, SET AT createUser -- AND THE RPC DECIDES WHETHER THE CREATOR MAY. It is required, validated here (one policy, the same as
//    set-user-password and provision-employee) before any service-role call, flagged must_change_password in the SAME call (app_metadata: service-role-only,
//    keyed by the Auth UUID), and never stored, logged, echoed or emailed. The strict-dominance rule (migration 240000: a creator holding fewer privileges than
//    the administrator they create could otherwise sign in as them) is evaluated INSIDE the transaction, against the access just granted; a refusal rolls
//    everything back and the account is deleted here. That is why this can be all-or-nothing.
//
// ⚠️ PROVENANCE. The account is stamped app_metadata.provisioning = { purpose: 'employee-login', caller, request_id, created_at } with a request id THIS FUNCTION
//    generates. The RPC accepts, on a first run, only an identity carrying that stamp for THIS caller, created moments ago and still unlinked, so a crafted call
//    cannot make an arbitrary existing Auth user an organization's administrator. Nothing about it comes from the browser.
//
// ⚠️ IDEMPOTENT. A repeat of a completed setup (same organization code, same administrator) must not create a second Auth user, profile, membership, employee,
//    role, grant or audit record. Layer 1 therefore REUSES the Auth identity of an existing profile for that login email -- but reuse is only ever legitimate for a
//    repeat, and this function cannot tell a repeat from an attempt to make an existing user of ANOTHER tenant an administrator here. The RPC can (natural keys:
//    code + parent + this login already ORG_ADMIN there) and refuses everything else. A reused identity is NEVER deleted on failure and NEVER has its password
//    changed: only an identity minted by THIS call is cleaned up.
//
// ⚠️ ERRORS ARE DELIBERATE AND DO NOT ENUMERATE. A duplicate administrator email (profile or Auth) gets one message; database error text is never echoed except
//    for allow-listed facts an authorized creator legitimately needs. The real detail goes to the function log under a `correlation_id` the caller can quote.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.57.4'
import { mustChangePassword, PASSWORD_CHANGE_REQUIRED } from '../_shared/session-guard.ts'

const SCHEMA = 'admin'
const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } })

// Mirrors set-user-password's own rule -- one password policy, not three.
const weakPassword = (v: unknown) => typeof v !== 'string' || v.length < 6 || !/[a-z]/i.test(v) || !/\d/.test(v)

const MSG = {
  session: 'Your session is not valid. Sign in again.',
  input: 'An organization code and name, and the administrator\'s first and last name, login email, display name and hire date, are required.',
  password: 'Use at least 6 characters including a letter and a number.',
  access: 'The access configuration is not valid: global roles are a list of role ids and company roles need an application and a name.',
  details: 'The administrator\'s personal, contact or address details are not valid.',
  forbidden: 'You are not authorized to create an organization there.',
  unavailable: 'Authorization could not be checked. Try again.',
  emailUnavailable: 'That email address cannot be used for a new administrator account.',
  identity: 'The administrator\'s login identity could not be created. Try again.',
  organization: 'The organization could not be completed. Nothing was saved; check the details and try again.',
  cleanup: 'The organization could not be completed and needs administrator attention.',
  credential: 'You cannot create this administrator: their access would equal or exceed your own, or you may not manage users in that organization. Nothing was saved.',
} as const

// Facts the CREATOR is entitled to learn from a failed setup. Everything else is generic. [pattern, message, status]
const ALLOWED: [RegExp, string, number][] = [
  [/organization code .+ is already in use/i, 'That organization code is already in use.', 400],
  [/not entitled to one or more of the requested applications/i, 'The parent organization is not entitled to one or more of the selected applications.', 400],
  [/already linked to an (employee|app user)/i, MSG.emailUnavailable, 409],
  [/one or more selected applications are unknown or inactive/i, 'One or more selected applications are unavailable.', 400],
  [/not an assignable global role for the selected applications/i, 'One of the selected global roles is not available to organization administrators for the selected applications.', 400],
  [/company role needs|company role must be|must be lists|access configuration must be/i, MSG.access, 400],
  [/cannot be used as the starting point for a company role/i, 'A company role cannot be based on the role you chose for that application.', 400],
  [/company role .+ is beyond your own authority|role .+ is beyond your own authority/i, 'A company role would carry more access than you hold, so you cannot create it.', 403],
  [/a role with code .+ already exists|role code must contain only/i, 'A role with that code already exists, or the code is not valid.', 400],
  [/cannot create this login/i, MSG.credential, 403],
  [/was not created for this request|already linked to an employee/i, MSG.identity, 409],
  [/personal information|contacts and addresses|contact needs|address needs|address field|date of birth|personal email|unsupported (personal|contact|address)|only a (phone contact|home address)|phone number may contain|phone contact must be|phone number is already recorded|active country|must be an object|not authorized to record/i, MSG.details, 400],
  [/cannot read workforce employees/i, 'The administrator could not be given access to Workforce Employees. Nothing was saved.', 400],
]

const EMAIL_RE = /^[^\s@]{1,64}@[^\s@]{1,190}\.[^\s@]{2,}$/
const DATE_RE = /^\d{4}-\d{2}-\d{2}$/
const ROLE_CODE_RE = /^[A-Za-z][A-Za-z0-9_]{0,63}$/
const EMPLOYMENT_TYPES = ['employee', 'contractor', 'intern']
const EMPLOYMENT_STATUSES = ['prospective', 'active', 'on_leave', 'on_notice', 'suspended']
const isId = (v: unknown): v is number => typeof v === 'number' && Number.isInteger(v) && v > 0
const isOptionalId = (v: unknown) => v == null || isId(v)
const text = (v: unknown, max: number) => (typeof v === 'string' ? v.trim().slice(0, max) : '')

function failure(requestId: string, stage: string, detail: unknown, status: number, error: string, extra: Record<string, unknown> = {}) {
  console.error(JSON.stringify({ fn: 'onboard-organization', stage, correlation_id: requestId, detail: String((detail as { message?: string })?.message ?? detail), ...extra }))
  return json({ error, correlation_id: requestId }, status)
}

type CompanyRole = { applicationId?: number; roleName?: string; roleCode?: string | null; description?: string | null; copyFromRoleId?: number | null }
type Body = {
  parentOrganizationId?: number | null
  organizationCode?: string
  organizationName?: string
  organizationType?: string
  countryId?: number | null
  stateId?: number | null
  cityId?: number | null
  timeZone?: string | null
  currencyCode?: string | null
  currencySymbol?: string | null
  /** Optional EXTRAS. The Administration Hub and Workforce are always added server-side. */
  applicationIds?: number[]
  /** Root-defined roles the organization will have. The server accepts only roles a platform administrator marked assignable by organization administrators. */
  globalRoleIds?: number[]
  /** Roles the new organization will own. */
  companyRoles?: CompanyRole[]
  /** The LOGIN email. */
  adminEmail?: string
  adminWorkEmail?: string | null
  adminDisplayName?: string
  adminFirstName?: string
  adminMiddleName?: string | null
  adminLastName?: string
  adminPreferredName?: string | null
  adminPhone?: string | null
  adminTitle?: string | null
  adminEmploymentType?: string
  adminEmploymentStatus?: string
  adminHireDate?: string
  adminPersonal?: { dateOfBirth?: string; gender?: string; maritalStatus?: string; nationality?: string; personalEmail?: string; personalPhone?: string }
  adminContacts?: { contactValue?: string }[]
  adminAddresses?: { addressLine1?: string; addressLine2?: string | null; cityName?: string; postalCode?: string | null; countryId?: number | null }[]
  /** REQUIRED. The temporary password the account is created with (the administrator must replace it at first sign-in). */
  adminPassword?: unknown
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors })
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405)

  const auth = req.headers.get('Authorization')
  if (!auth) return json({ error: 'Missing Authorization header' }, 401)

  let body: Body
  try {
    body = await req.json()
  } catch {
    return json({ error: 'Invalid JSON body' }, 400)
  }

  const url = Deno.env.get('SUPABASE_URL')!
  const anon = Deno.env.get('SUPABASE_ANON_KEY')!
  const requestId = crypto.randomUUID()

  // ── AUTHENTICATE + AUTHORIZE, on the caller's own client. No service-role client exists yet. ──
  const caller = createClient(url, anon, { global: { headers: { Authorization: auth } } })
  const identity = await caller.auth.getUser()
  if (!identity.data.user) return json({ error: MSG.session }, 401)
  // A session that must still change its temporary password may do nothing else (see _shared/session-guard.ts). Refused before any service-role client exists.
  if (mustChangePassword(identity.data.user, auth)) return json({ error: PASSWORD_CHANGE_REQUIRED }, 403)

  // Validated before anything is written or any service-role call is made, so a bad request costs nothing.
  if (weakPassword(body.adminPassword)) return json({ error: MSG.password }, 400)
  const password = body.adminPassword as string

  const email = text(body.adminEmail, 254).toLowerCase()
  const workEmail = text(body.adminWorkEmail, 254).toLowerCase()
  const displayName = text(body.adminDisplayName, 200)
  const firstName = text(body.adminFirstName, 100)
  const lastName = text(body.adminLastName, 100)
  const code = text(body.organizationCode, 64)
  const name = text(body.organizationName, 200)
  const employmentType = text(body.adminEmploymentType, 20) || 'employee'
  const employmentStatus = text(body.adminEmploymentStatus, 20) || 'active'
  const hireDate = text(body.adminHireDate, 10)
  if (
    !code || !name || !firstName || !lastName || !displayName ||
    !EMAIL_RE.test(email) || (workEmail && !EMAIL_RE.test(workEmail)) ||
    !DATE_RE.test(hireDate) ||
    !EMPLOYMENT_TYPES.includes(employmentType) || !EMPLOYMENT_STATUSES.includes(employmentStatus) ||
    !isOptionalId(body.parentOrganizationId) ||
    !(body.applicationIds === undefined || (Array.isArray(body.applicationIds) && body.applicationIds.length <= 100 && body.applicationIds.every(isId)))
  ) {
    return json({ error: MSG.input }, 400)
  }

  // The access configuration and the administrator's details are validated in SHAPE here (their MEANING -- assignable, provisioned, authority -- is the RPC's).
  const globalRoleIds = body.globalRoleIds ?? []
  const companyRoles = body.companyRoles ?? []
  if (
    !Array.isArray(globalRoleIds) || globalRoleIds.length > 100 || !globalRoleIds.every(isId) ||
    !Array.isArray(companyRoles) || companyRoles.length > 20 ||
    !companyRoles.every((r) => r !== null && typeof r === 'object' && isId(r.applicationId) && text(r.roleName, 101) !== '' && text(r.roleName, 101).length <= 100 &&
      (r.roleCode == null || (typeof r.roleCode === 'string' && (r.roleCode === '' || ROLE_CODE_RE.test(r.roleCode)))) && isOptionalId(r.copyFromRoleId))
  ) {
    return json({ error: MSG.access }, 400)
  }
  const personal = body.adminPersonal ?? {}
  const contacts = Array.isArray(body.adminContacts) ? body.adminContacts : []
  const addresses = Array.isArray(body.adminAddresses) ? body.adminAddresses : []
  if (
    !(typeof personal === 'object' && personal !== null && !Array.isArray(personal) && Object.values(personal).every((v) => v == null || typeof v === 'string')) ||
    (body.adminContacts !== undefined && !Array.isArray(body.adminContacts)) || (body.adminAddresses !== undefined && !Array.isArray(body.adminAddresses)) ||
    contacts.length > 5 || addresses.length > 5 ||
    !contacts.every((c) => c !== null && typeof c === 'object' && (c.contactValue === undefined || typeof c.contactValue === 'string')) ||
    !addresses.every((a) => a !== null && typeof a === 'object' && [a.addressLine1, a.addressLine2, a.cityName, a.postalCode].every((v) => v == null || typeof v === 'string') && isOptionalId(a.countryId))
  ) {
    return json({ error: MSG.details }, 400)
  }

  const allowed = await caller.schema(SCHEMA).rpc('fn_can_create_organization', {
    p_parent_organization_id: body.parentOrganizationId ?? null,
  })
  if (allowed.error) return failure(requestId, 'authorize', allowed.error, 503, MSG.unavailable)
  if (allowed.data !== true) return json({ error: MSG.forbidden }, 403)

  // ── Only now does the service-role client exist. ──
  const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
  const admin = createClient(url, service)

  // ── LAYER 1: the administrator's Auth identity -- minted here, with the password, or (repeat) located ──
  let authUserId: string
  let freshlyMinted = false
  // There is no profile table to probe any more: Auth itself refuses a login email that is already registered (createUser below -> 409 'email unavailable'). A repeat of an
  // already-COMPLETED setup therefore reads as 'email unavailable' (the RPC still recognises a repeat by its natural keys if the identity were supplied again).
  {
    const made = await admin.auth.admin.createUser({
      email,
      password,
      email_confirm: true,
      // app_metadata is service-role-only: the forced-change flag (see set-user-password) and the provenance stamp the RPC verifies.
      app_metadata: {
        must_change_password: true,
        provisioning: { purpose: 'employee-login', caller: identity.data.user.id, request_id: requestId, created_at: new Date().toISOString() },
      },
    })
    if (made.error || !made.data.user) {
      if (/already.*(registered|exists)/i.test(made.error?.message ?? '')) return json({ error: MSG.emailUnavailable }, 409)
      return failure(requestId, 'create-auth-user', made.error ?? 'no user returned', 502, MSG.identity)
    }
    authUserId = made.data.user.id
    freshlyMinted = true
  }

  // ── LAYER 2: one transaction ──
  const result = await caller.schema(SCHEMA).rpc('fn_complete_organization_setup', {
    p_payload: {
      organization: {
        parent_organization_id: body.parentOrganizationId ?? null,
        code: code.toUpperCase(),
        name,
        type: body.organizationType ?? 'OPERATING_ENTITY',
        country_id: body.countryId ?? null,
        state_id: body.stateId ?? null,
        city_id: body.cityId ?? null,
        time_zone: body.timeZone ?? null,
        currency_code: body.currencyCode ?? null,
        currency_symbol: body.currencySymbol ?? null,
      },
      application_ids: body.applicationIds ?? [],
      // The first administrator must appear in Workforce Employees the moment setup completes: always provisioned, never optional here.
      require_workforce: true,
      access: {
        global_role_ids: globalRoleIds,
        company_roles: companyRoles.map((r) => ({
          application_id: r.applicationId,
          role_name: text(r.roleName, 100),
          role_code: r.roleCode ? text(r.roleCode, 64) : null,
          description: text(r.description, 500) || null,
          copy_from_role_id: r.copyFromRoleId ?? null,
        })),
      },
      admin: {
        auth_user_id: authUserId,
        login_email: email,
        invitation_email: workEmail || null,
        request_id: requestId,
        display_name: displayName,
        first_name: firstName,
        last_name: lastName,
        phone: text(body.adminPhone, 40) || null,
        employee: {
          first_name: firstName,
          middle_name: text(body.adminMiddleName, 100) || null,
          last_name: lastName,
          preferred_name: text(body.adminPreferredName, 100) || null,
          // ⚠️ NO work_location, on purpose: a new organization owns no location record, and the legacy free-text
          //    column is retired (wfo.fn_create_employee_record refuses it). Workforce assigns a location later.
          work_email: workEmail || email,
          work_phone: text(body.adminPhone, 40) || null,
          title: text(body.adminTitle, 200) || null,
          employment_type: employmentType,
          employment_status: employmentStatus,
          hire_date: hireDate,
        },
        personal: {
          date_of_birth: text(personal.dateOfBirth, 10) || null, gender: text(personal.gender, 50) || null, marital_status: text(personal.maritalStatus, 50) || null,
          nationality: text(personal.nationality, 100) || null, personal_email: text(personal.personalEmail, 254) || null, personal_phone: text(personal.personalPhone, 40) || null,
        },
        contacts: contacts.map((c) => ({ contact_value: text(c.contactValue, 200) })).filter((c) => c.contact_value !== ''),
        // A blank block is nothing to record; a PARTLY filled one is forwarded so the RPC refuses it (an address needs a first line and a city).
        addresses: addresses
          .map((a) => ({
            address_line1: text(a.addressLine1, 200), address_line2: text(a.addressLine2, 200) || null, city_name: text(a.cityName, 100), postal_code: text(a.postalCode, 20) || null,
            ...(a.countryId ? { country_id: a.countryId } : {}),
          }))
          .filter((a) => a.address_line1 !== '' || a.address_line2 !== null || a.city_name !== '' || a.postal_code !== null),
      },
    },
  })

  if (result.error) {
    // Only an identity minted by THIS call is ours to delete.
    if (freshlyMinted) {
      const cleanup = await admin.auth.admin.deleteUser(authUserId)
      if (cleanup.error) {
        return failure(requestId, 'setup-and-cleanup', result.error, 500, MSG.cleanup, { orphanedAuthUserId: authUserId, cleanupError: cleanup.error.message })
      }
    }
    const known = ALLOWED.find(([re]) => re.test(result.error.message ?? ''))
    return failure(requestId, 'setup', result.error, known ? known[2] : 400, known ? known[1] : MSG.organization)
  }

  return json({ success: true, ...(result.data as Record<string, unknown>) })
})
