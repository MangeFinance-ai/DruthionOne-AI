// Layer 1 of App User creation: the Supabase Auth identity, and nothing else.
//
// ⚠️ THIS EXISTS BECAUSE POSTGRES CANNOT CREATE AN AUTH USER. auth.admin.createUser requires the
//    service-role key over HTTP; no RPC, trigger or SECURITY DEFINER function can perform it.
//    So the operation is split, and the split is the whole design:
//
//      LAYER 1 (here)  -- create the Auth identity with the service-role client. If this fails,
//                         STOP: no database row is written.
//      LAYER 2 (below) -- admin.fn_create_app_user_profile, ONE transaction that writes
//                         app_user + user_organization and calls fn_assign_access.
//
// ⚠️ AUTHORIZATION RUNS FIRST, ON THE CALLER'S OWN JWT, BEFORE THE SERVICE-ROLE CLIENT IS EVEN
//    CONSTRUCTED. Layer 2 authorizes too, but by then an Auth identity has already been minted -- so
//    "Layer 2 will refuse it" is not a boundary, it is a cleanup job. Without this check any signed-in
//    user could mint Auth accounts for arbitrary emails (and learn which emails already exist from the
//    error) simply by calling this function. The check is the same oracle Layer 2 uses
//    (admin.fn_can_manage_user_organization, evaluated for auth.uid() from the JWT), so the two can
//    never disagree about who may do this. set-user-password already followed this order.
//
// ⚠️ LAYER 2 IS CALLED WITH THE CALLER'S JWT, NOT THE SERVICE-ROLE KEY, AND THAT IS DELIBERATE.
//    The acting administrator must be derived from the session server-side, inside Postgres, and
//    kept separate from the auth_user_id of the user being created. Calling layer 2 service-role
//    would leave auth.uid() null and the function refuses -- an unauthenticated caller must not
//    be able to name its own authorizing identity.
//
// ⚠️ A LAYER-2 FAILURE AFTER LAYER 1 SUCCEEDED IS REPORTED, NEVER SWALLOWED. The Auth user now
//    exists with no profile. This function deletes it to keep the two sides consistent, and if
//    even that fails it says so explicitly (with a correlation_id) and logs the dangling identity's id
//    server-side, so it can be cleaned up by hand. It never reports success in either case.
//
// ⚠️ ERRORS ARE DELIBERATE AND DO NOT ENUMERATE. A duplicate app_user email and an Auth-level "already
//    registered" produce the SAME message; database error text is never echoed (it can contain emails,
//    ids and organization names). The real detail goes to the function log under a `correlation_id` the
//    caller can quote. Nothing here tells a caller whether an email address exists.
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

// A server-only bootstrap value, immediately replaced when the user sets their own password
// through the reset link. Never stored by this application, displayed, emailed or logged.
const secret = () =>
  crypto.getRandomValues(new Uint8Array(32)).reduce((s, b) => s + b.toString(16).padStart(2, '0'), '')

const MSG = {
  session: 'Your session is not valid. Sign in again.',
  input: 'A valid email address, a display name and an organization are required.',
  forbidden: 'You are not authorized to create app users in that organization.',
  unavailable: 'Authorization could not be checked. Try again.',
  emailUnavailable: 'That email address cannot be used for a new account.',
  identity: 'The login identity could not be created. Try again.',
  profile: 'The account could not be created. Check the selected organization and role, then try again.',
  cleanup: 'The account could not be created and needs administrator attention.',
} as const

// Deliberately loose: real validation is the Auth server's. This only rejects what is obviously not an address.
const EMAIL_RE = /^[^\s@]{1,64}@[^\s@]{1,190}\.[^\s@]{2,}$/
const isId = (v: unknown): v is number => typeof v === 'number' && Number.isInteger(v) && v > 0

// Logs the real detail server-side and gives the caller only a reference to quote.
function failure(stage: string, detail: unknown, status: number, error: string, extra: Record<string, unknown> = {}) {
  const correlationId = crypto.randomUUID()
  console.error(JSON.stringify({ fn: 'create-app-user', stage, correlation_id: correlationId, detail: String((detail as { message?: string })?.message ?? detail), ...extra }))
  return json({ error, correlation_id: correlationId }, status)
}

type Body = {
  email?: string
  displayName?: string
  firstName?: string | null
  lastName?: string | null
  organizationId?: number
  roleId?: number | null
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

  // ── AUTHENTICATE + AUTHORIZE, on the caller's own client. No service-role client exists yet. ──
  const caller = createClient(url, anon, { global: { headers: { Authorization: auth } } })
  const identity = await caller.auth.getUser()
  if (!identity.data.user) return json({ error: MSG.session }, 401)
  // A session that must still change its temporary password may do nothing else (see _shared/session-guard.ts). Refused before any service-role client exists.
  if (mustChangePassword(identity.data.user, auth)) return json({ error: PASSWORD_CHANGE_REQUIRED }, 403)

  const email = (body.email ?? '').trim().toLowerCase()
  const displayName = (body.displayName ?? '').trim()
  if (
    !EMAIL_RE.test(email) || email.length > 254 ||
    !displayName || displayName.length > 200 ||
    !isId(body.organizationId) ||
    !(body.roleId == null || isId(body.roleId))
  ) {
    return json({ error: MSG.input }, 400)
  }

  const allowed = await caller.schema(SCHEMA).rpc('fn_can_manage_user_organization', {
    p_organization_id: body.organizationId,
    p_privilege_code: 'CREATE',
  })
  if (allowed.error) return failure('authorize', allowed.error, 503, MSG.unavailable)
  if (allowed.data !== true) return json({ error: MSG.forbidden }, 403)

  // ── Only now does the service-role client exist. ──
  const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
  const admin = createClient(url, service)

  // ── LAYER 1 ────────────────────────────────────────────────────────────────
  // ⚠️ THE DUPLICATE CHECK RUNS BEFORE THE AUTH CALL. Layer 2 refuses a duplicate email too, but
  //    only after an Auth identity would already have been minted -- checking here means the
  //    common mistake never creates one that has to be cleaned up.
  const existing = await admin.schema(SCHEMA).from('app_user').select('user_id').eq('email', email).maybeSingle()
  if (existing.error) return failure('duplicate-check', existing.error, 500, MSG.identity)
  if (existing.data) return json({ error: MSG.emailUnavailable }, 409)

  const made = await admin.auth.admin.createUser({ email, password: secret(), email_confirm: true })
  if (made.error || !made.data.user) {
    // An Auth-level "already registered" is the same fact as an app_user duplicate: say the same thing.
    if (/already.*(registered|exists)/i.test(made.error?.message ?? '')) return json({ error: MSG.emailUnavailable }, 409)
    return failure('create-auth-user', made.error ?? 'no user returned', 502, MSG.identity)
  }
  const authUserId = made.data.user.id

  // ── LAYER 2 ────────────────────────────────────────────────────────────────
  const profile = await caller.schema(SCHEMA).rpc('fn_create_app_user_profile', {
    p_auth_user_id: authUserId,
    p_organization_id: body.organizationId,
    p_email: email,
    p_display_name: displayName,
    p_first_name: body.firstName ?? null,
    p_last_name: body.lastName ?? null,
    p_role_id: body.roleId ?? null,
  })

  if (profile.error) {
    const cleanup = await admin.auth.admin.deleteUser(authUserId)
    if (cleanup.error) {
      // The dangling identity's id goes to the LOG, never to the caller.
      return failure('profile-and-cleanup', profile.error, 500, MSG.cleanup, { orphanedAuthUserId: authUserId, cleanupError: cleanup.error.message })
    }
    return failure('profile', profile.error, 400, MSG.profile)
  }

  return json({ success: true, ...(profile.data as Record<string, unknown>) })
})
