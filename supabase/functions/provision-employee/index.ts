// Workforce employee WITH a NEW application login, server side -- and "Add Login" for an employee that already exists.
//
// This function exists for ONE reason: a brand-new login needs an Auth user, and only the service-role key over HTTP can create
// one. Employees WITHOUT a login do not come here at all: the browser calls wfo.fn_provision_employee directly (mode 'none'),
// which authorizes its own caller. Two shapes of request, ONE code path:
//
//      create     { employee, loginEmail, password, access }      -> wfo.fn_provision_employee mode 'new'
//      Add Login  { employeeId, loginEmail, password, access }    -> wfo.fn_provision_employee mode 'add'  (the employee is
//                                                                    PRESERVED; the identity is linked to it; never a second one)
//
//      PRE-FLIGHT (here)  -- wfo.fn_can_provision_employee_login(), on the CALLER'S JWT, before anything is minted. It is also a
//                            VERSION check: a database without migration 270000 answers "function not found", and this function then
//                            refuses (503) instead of minting against an RPC that enforces neither provenance nor the credential gate.
//      LAYER 1 (here)     -- ONE Auth Admin call creates the account with the creator-typed password, must_change_password = true,
//                            and a provenance stamp in app_metadata. Nothing is ever created with a random secret and changed later.
//      LAYER 2 (below)    -- wfo.fn_provision_employee, ONE transaction: login profile + ACTIVE membership, the Workforce employee
//                            keyed by the Auth UUID (created, or linked), every selected application role, the credential gate
//                            (admin.fn_can_reset_user_credentials -- the strict-dominance rule) and the audit row. Any failure
//                            rolls all of it back.
//      CLEANUP (here)     -- a failure after Layer 1 deletes the account THIS call minted, so from the administrator's point of
//                            view the result is all-or-nothing: login + membership + employee + grants all exist, or none do.
//
// ⚠️ REPLAY-SAFE (300000). A create request carries `clientRequestId` (a uuid the browser makes once per submission attempt). BEFORE anything is
//    minted, wfo.fn_employee_by_request looks it up: a replay returns the employee that request already created and mints NOTHING. The lookup
//    is also the version check for the create path -- a database without 300000 has no such function, this function answers 503, and personal /
//    contact / address data can never be silently dropped by an older RPC. The RPC refuses a replay that asks for a login too (23505), and the
//    account minted for it is deleted like any other failure.
// ⚠️ THE ORGANIZATION IS NEVER IN THE REQUEST. The RPC uses the caller's ACTIVE organization, derived server-side; a crafted body
//    cannot provision into another organization or attach a login to another organization's employee. Applications and roles are
//    validated against it inside the transaction (provisioned to it; a global template or owned by it; enabled for it).
// ⚠️ THE PASSWORD IS SET AT createUser, AND ITS AUTHORITY IS DECIDED INSIDE THE TRANSACTION. The account exists (with a password
//    nobody else knows) for the moment between Layer 1 and Layer 2; if Layer 2 refuses -- including because the creator would not
//    dominate the new login (240000) -- the account is deleted. The password is never stored, logged, echoed or emailed. There is
//    no recovery-email fallback any more: a create either yields a login with the password the creator typed, or nothing.
// ⚠️ PROVENANCE (270000). The stamp in app_metadata.provisioning -- {purpose, caller, request_id, created_at} -- is what lets the RPC
//    accept this identity. app_metadata is writable ONLY with the service-role key, so a browser cannot forge it. The request id is
//    generated HERE (never taken from the body) and is also the correlation id in every log line and error response.
// ⚠️ A failure after Layer 1 deletes the identity THIS call minted (and only that). The response never carries database text; the
//    detail goes to the log under the correlation id the caller can quote. If the DELETE itself fails, the account is logged as
//    orphaned (`orphanedAuthUserId`) and the response escalates; the stamp expires after 5 minutes, so it cannot be adopted later.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.57.4'
import { mustChangePassword, PASSWORD_CHANGE_REQUIRED } from '../_shared/session-guard.ts'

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
  input: 'An employee\'s first and last name, work email, hire date and a valid login email are required.',
  inputAddLogin: 'An employee and a valid login email are required.',
  requestId: 'This request could not be identified. Reload the page and try again.',
  password: 'Use at least 6 characters including a letter and a number.',
  forbidden: 'You are not authorized to create an employee with an application login.',
  unavailable: 'Authorization could not be checked. Try again.',
  upgrade: 'Creating a login is not available yet: the Workforce database upgrade has not been applied.',
  emailUnavailable: 'That email address cannot be used for a new login.',
  identity: 'The login identity could not be created. Try again.',
  provision: 'The employee could not be created. Nothing was saved; check the details and try again.',
  provisionAddLogin: 'The login could not be added. Nothing was saved; check the details and try again.',
  cleanup: 'The employee could not be created and needs administrator attention.',
} as const

// Facts an authorized creator legitimately needs. Everything else is generic.
const ALLOWED: [RegExp, string, number][] = [
  [/not provisioned to this organization/i, 'One of the selected applications is not provisioned to this organization.', 400],
  [/cannot be assigned for application|is not enabled for this organization/i, 'One of the selected roles cannot be assigned in this organization.', 400],
  [/not authorized to create an employee/i, MSG.forbidden, 403],
  [/beyond your own authority/i, 'One of the selected roles is beyond your own authority, so you cannot grant it.', 403],
  [/already processed/i, 'This request was already processed.', 409],
  [/personal information|contacts and addresses|contact needs|address needs|address field|Date of birth|Personal email|Unsupported (personal|contact|address)|Only a (phone contact|home address)|phone number may contain|phone contact must be|phone number is already recorded|active country|must be an object|not authorized to record/i, 'The personal, contact or address details are not valid, or you may not record them. Nothing was saved.', 400],
  [/cannot create this login/i, 'You cannot create this login: its access would equal or exceed your own, or you may not manage users in this organization.', 403],
  [/does not belong to organization|inactive and cannot receive new assignments/i, 'The department, job, manager or work location is not available in this organization.', 400],
  [/already linked to an app user|app user with the email .* already exists/i, MSG.emailUnavailable, 409],
  [/employee not found in this organization/i, 'That employee was not found in this organization.', 404],
  [/employee already has a login/i, 'That employee already has a login.', 409],
  [/terminated employee cannot be given a login/i, 'A terminated employee cannot be given a login.', 409],
]

const EMAIL_RE = /^[^\s@]{1,64}@[^\s@]{1,190}\.[^\s@]{2,}$/
const DATE_RE = /^\d{4}-\d{2}-\d{2}$/
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const isId = (v: unknown): v is number => typeof v === 'number' && Number.isInteger(v) && v > 0
const text = (v: unknown, max: number) => (typeof v === 'string' ? v.trim().slice(0, max) : '')
const uuidOrNull = (v: unknown) => (typeof v === 'string' && UUID_RE.test(v) ? v : null)
// PostgREST answers PGRST202 for a function it cannot find; Postgres itself answers 42883.
const missingFunction = (e: { code?: string; message?: string }) =>
  e.code === 'PGRST202' || e.code === '42883' || /could not find the function|function .* does not exist/i.test(e.message ?? '')

// `expose`: ALSO return the database's SQLSTATE and message in `detail`. Used ONLY for a failure the ALLOWED list does not recognise, and only AFTER the caller was authorized as a provisioning
// administrator (fn_can_provision_employee_login) -- so an administrator sees WHY ("42P10 ...") next to the reference instead of a bare "Nothing was saved". Never used before authorization.
function failure(requestId: string, stage: string, detail: unknown, status: number, error: string, extra: Record<string, unknown> = {}, expose = false) {
  console.error(JSON.stringify({ fn: 'provision-employee', stage, correlation_id: requestId, detail: String((detail as { message?: string })?.message ?? detail), ...extra }))
  const d = detail as { code?: unknown; message?: unknown } | null
  const exposed = expose && d ? { detail: { code: typeof d.code === 'string' ? d.code.slice(0, 10) : null, message: String(d.message ?? '').slice(0, 300) } } : {}
  return json({ error, correlation_id: requestId, ...exposed }, status)
}

type Body = {
  employee?: {
    firstName?: string; middleName?: string | null; lastName?: string; preferredName?: string | null
    workEmail?: string; workPhone?: string | null; title?: string | null
    departmentId?: string | null; jobId?: string | null; managerEmployeeId?: string | null
    employmentType?: string; employmentStatus?: string; hireDate?: string; workLocationId?: string | null
  }
  /** Present = Add Login for THIS existing employee (and `employee` is ignored: no second employee record is ever made). */
  employeeId?: string
  /** REQUIRED for a create: one uuid per submission attempt. The server refuses to create a second employee for it. */
  clientRequestId?: string
  personal?: { dateOfBirth?: string; gender?: string; maritalStatus?: string; nationality?: string; personalEmail?: string; personalPhone?: string }
  contacts?: { contactValue?: string }[]
  addresses?: { addressLine1?: string; addressLine2?: string | null; cityName?: string; postalCode?: string | null; countryId?: number | null; stateId?: number | null }[]
  loginEmail?: string
  access?: { applicationId?: number; roleId?: number }[]
  /** REQUIRED. The temporary password the creator types; set at createUser, never stored, logged or echoed. */
  password?: unknown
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
  // Generated here, never taken from the body: it is the provenance request id AND the correlation id of every log line.
  const requestId = crypto.randomUUID()

  // ── AUTHENTICATE + AUTHORIZE, on the caller's own client. No service-role client exists yet. ──
  const caller = createClient(url, anon, { global: { headers: { Authorization: auth } } })
  const identity = await caller.auth.getUser()
  if (!identity.data.user) return json({ error: MSG.session }, 401)
  // A session that must still change its temporary password may do nothing else (see _shared/session-guard.ts). Refused before any service-role client exists.
  if (mustChangePassword(identity.data.user, auth)) return json({ error: PASSWORD_CHANGE_REQUIRED }, 403)

  // Validated before anything is written or any service-role call is made, so a bad request costs nothing.
  // The password is REQUIRED: a login is created with the password the creator typed, or not at all.
  if (weakPassword(body.password)) return json({ error: MSG.password }, 400)
  const password = body.password as string

  const addLogin = body.employeeId !== undefined && body.employeeId !== null
  const e = body.employee ?? {}
  const loginEmail = text(body.loginEmail, 254).toLowerCase()
  const workEmail = text(e.workEmail, 254)
  const employmentType = text(e.employmentType, 20) || 'employee'
  const employmentStatus = text(e.employmentStatus, 20) || 'active'
  const access = Array.isArray(body.access) ? body.access : []
  const employeeId = uuidOrNull(body.employeeId)
  const clientRequestId = uuidOrNull(body.clientRequestId)
  const personal = body.personal ?? {}
  const contacts = Array.isArray(body.contacts) ? body.contacts : []
  const addresses = Array.isArray(body.addresses) ? body.addresses : []
  const detailsOk =
    typeof personal === 'object' && personal !== null && !Array.isArray(personal) &&
    Object.values(personal).every((v) => v == null || typeof v === 'string') &&
    (body.contacts === undefined || Array.isArray(body.contacts)) && (body.addresses === undefined || Array.isArray(body.addresses)) &&
    contacts.length <= 5 && addresses.length <= 5 &&
    contacts.every((c) => c !== null && typeof c === 'object' && (c.contactValue === undefined || typeof c.contactValue === 'string')) &&
    addresses.every((a) => a !== null && typeof a === 'object' && [a.addressLine1, a.addressLine2, a.cityName, a.postalCode].every((v) => v == null || typeof v === 'string') &&
      [a.countryId, a.stateId].every((v) => v == null || (Number.isSafeInteger(v) && (v as number) > 0)))
  const accessOk = access.length <= 50 && access.every((a) => isId(a?.applicationId) && isId(a?.roleId))
  if (addLogin) {
    if (employeeId === null || !EMAIL_RE.test(loginEmail) || !accessOk) return json({ error: MSG.inputAddLogin }, 400)
  } else if (
    !text(e.firstName, 100) || !text(e.lastName, 100) || !EMAIL_RE.test(workEmail) || !EMAIL_RE.test(loginEmail) ||
    !DATE_RE.test(text(e.hireDate, 10)) ||
    !['employee', 'contractor', 'intern'].includes(employmentType) ||
    !['prospective', 'active', 'on_leave', 'on_notice', 'suspended'].includes(employmentStatus) ||
    !accessOk ||
    ![e.departmentId, e.jobId, e.managerEmployeeId, e.workLocationId].every((v) => v == null || uuidOrNull(v) !== null) ||
    !detailsOk
  ) {
    return json({ error: MSG.input }, 400)
  }
  if (!addLogin && clientRequestId === null) return json({ error: MSG.requestId }, 400)

  const allowed = await caller.schema('wfo').rpc('fn_can_provision_employee_login')
  if (allowed.error) {
    return missingFunction(allowed.error)
      ? failure(requestId, 'not-upgraded', allowed.error, 503, MSG.upgrade)
      : failure(requestId, 'authorize', allowed.error, 503, MSG.unavailable)
  }
  if (allowed.data !== true) return json({ error: MSG.forbidden }, 403)

  // ── REPLAY + VERSION CHECK (create only), still on the caller's own client: nothing has been minted ──
  if (!addLogin) {
    const replay = await caller.schema('wfo').rpc('fn_employee_by_request', { p_client_request_id: clientRequestId })
    if (replay.error) {
      return missingFunction(replay.error)
        ? failure(requestId, 'not-upgraded', replay.error, 503, MSG.upgrade)
        : failure(requestId, 'replay-check', replay.error, 503, MSG.unavailable)
    }
    if (replay.data) return json({ success: true, ...(replay.data as Record<string, unknown>) })
  }

  // ── Only now does the service-role client exist. ──
  const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
  const admin = createClient(url, service)

  // ── LAYER 1: the account, with the creator's password and the forced-change flag, in ONE Auth Admin call ──
  const made = await admin.auth.admin.createUser({
    email: loginEmail,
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
  const authUserId = made.data.user.id

  // ── LAYER 2: one transaction ──
  const login = { mode: addLogin ? 'add' : 'new', auth_user_id: authUserId, login_email: loginEmail, request_id: requestId }
  const accessPayload = access.map((a) => ({ application_id: a.applicationId, role_id: a.roleId }))
  const result = await caller.schema('wfo').rpc('fn_provision_employee', {
    p_payload: addLogin
      ? { employee_id: employeeId, login, access: accessPayload }
      : {
        employee: {
          first_name: text(e.firstName, 100),
          middle_name: text(e.middleName, 100) || null,
          last_name: text(e.lastName, 100),
          preferred_name: text(e.preferredName, 100) || null,
          work_email: workEmail,
          work_phone: text(e.workPhone, 40) || null,
          title: text(e.title, 200) || null,
          department_id: e.departmentId || null,
          job_id: e.jobId || null,
          manager_employee_id: e.managerEmployeeId || null,
          employment_type: employmentType,
          employment_status: employmentStatus,
          hire_date: text(e.hireDate, 10),
          // ⚠️ work_location_id ONLY. The legacy free-text `work_location` is retired: never sent, and refused server-side.
          work_location_id: e.workLocationId || null,
        },
        login,
        access: accessPayload,
        client_request_id: clientRequestId,
        personal: {
          date_of_birth: text(personal.dateOfBirth, 10) || null, gender: text(personal.gender, 50) || null, marital_status: text(personal.maritalStatus, 50) || null,
          nationality: text(personal.nationality, 100) || null, personal_email: text(personal.personalEmail, 254) || null, personal_phone: text(personal.personalPhone, 40) || null,
        },
        contacts: contacts.map((c) => ({ contact_value: text(c.contactValue, 200) })).filter((c) => c.contact_value !== ''),
        // A blank block is nothing to record; a PARTLY filled one is forwarded so the RPC refuses it (an address needs a first line and a city).
        addresses: addresses
          // The chosen country goes through too; without it the address fell back to the organization's country, and the
          // database's postal-code and city-in-country checks judged it against the wrong one. state_id is NOT forwarded:
          // fn_write_employee_profile refuses any address key outside its allow-list, and the database fills the state from the city.
          .map((a) => ({ address_line1: text(a.addressLine1, 200), address_line2: text(a.addressLine2, 200) || null, city_name: text(a.cityName, 100), postal_code: text(a.postalCode, 20) || null,
            ...(a.countryId != null ? { country_id: a.countryId } : {}) }))
          .filter((a) => a.address_line1 !== '' || a.address_line2 !== null || a.city_name !== '' || a.postal_code !== null),
      },
  })

  if (result.error) {
    const cleanup = await admin.auth.admin.deleteUser(authUserId)
    if (cleanup.error) {
      return failure(requestId, 'provision-and-cleanup', result.error, 500, MSG.cleanup, { orphanedAuthUserId: authUserId, cleanupError: cleanup.error.message })
    }
    const known = ALLOWED.find(([re]) => re.test(result.error.message ?? ''))
    return failure(requestId, addLogin ? 'add-login' : 'provision', result.error, known ? known[2] : 400, known ? known[1] : addLogin ? MSG.provisionAddLogin : MSG.provision, {}, !known)
  }

  return json({ success: true, ...(result.data as Record<string, unknown>) })
})
