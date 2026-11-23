// Admin-initiated password set/reset -- ADDITIVE to the existing invitation-link flow, not a
// replacement (confirmed with the product owner before building this). The invitation flow
// (provision-from-request -> set-temporary-password) stays exactly as it is for whoever prefers it;
// this is the second path for a System Administrator who wants to set a password directly.
//
// ⚠️ THE SAME auth.admin.updateUserById(authUserId, { password }) CALL set-temporary-password's
//    activate branch already uses -- no second password-setting mechanism, no plaintext storage
//    anywhere, ever. The only new thing here is WHO is allowed to trigger it and how they
//    authenticate: an authenticated administrator's own session, not an anonymous single-use token.
//
// ⚠️ AUTHORIZATION RUNS ON THE CALLER'S OWN JWT, INSIDE POSTGRES, BEFORE THE SERVICE-ROLE CLIENT
//    EVER TOUCHES THE DATABASE OR AUTH -- INCLUDING THE LOOKUP OF THE TARGET. The decision is
//    admin.fn_can_reset_user_credentials(target) (migration 20260930240000): the caller is an active
//    account, is not the target, may manage users in the target's home organization, AND strictly
//    DOMINATES the target's effective privileges in every organization the target has standing in.
//    That last clause is the point. The check this function used to make (manage users in the target's
//    HOME organization) said nothing about what the TARGET can do, so an Organization Admin could reset a
//    platform administrator's -- or a peer's -- password and sign in as them. Equal or higher privilege
//    is refused; a platform administrator can reset any non-administrator.
//
// ⚠️ ONE RESPONSE FOR EVERY REFUSAL. No such user, no linked login, the caller themself, no standing over
//    the user's organization, insufficient dominance: all return the same 403. The previous version read
//    the target with the service-role key BEFORE authorizing and answered 404 vs 403, which let any
//    administrator probe which user ids exist. The target row is now read only after the caller is
//    authorized, and only then may "this account has no login yet" be said.
//
// ⚠️ KNOWN LIMIT: the JS admin API cannot revoke a user's existing sessions, so a session opened before the
//    reset stays valid until it expires. Tracked in the closure report.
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

// Mirrors set-temporary-password's own rule -- one password policy, not two.
function passwordError(v: unknown): string | null {
  return typeof v !== 'string' || v.length < 6 || !/[a-z]/i.test(v) || !/\d/.test(v)
    ? 'Use at least 6 characters including a letter and a number.'
    : null
}

const MSG = {
  session: 'Your session is not valid. Sign in again.',
  input: 'A user is required.',
  forbidden: 'You are not authorized to set a password for this account.',
  unavailable: 'Authorization could not be checked. Try again.',
  noLogin: 'This account has no login yet. Use the invitation workflow first.',
  failed: 'The password could not be set. Try again.',
} as const

function failure(stage: string, detail: unknown, status: number, error: string) {
  const correlationId = crypto.randomUUID()
  console.error(JSON.stringify({ fn: 'set-user-password', stage, correlation_id: correlationId, detail: String((detail as { message?: string })?.message ?? detail) }))
  return json({ error, correlation_id: correlationId }, status)
}

type Body = { authUserId?: string; password?: string; mustChangePassword?: boolean }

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

  const caller = createClient(url, anon, { global: { headers: { Authorization: auth } } })
  const identity = await caller.auth.getUser()
  if (!identity.data.user) return json({ error: MSG.session }, 401)
  // A session that must still change its temporary password may do nothing else (see _shared/session-guard.ts). Refused before any service-role client exists.
  if (mustChangePassword(identity.data.user, auth)) return json({ error: PASSWORD_CHANGE_REQUIRED }, 403)

  const uuidShape = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
  if (typeof body.authUserId !== 'string' || !uuidShape.test(body.authUserId)) return json({ error: MSG.input }, 400)
  const targetAuthUserId = body.authUserId.toLowerCase()
  const passwordProblem = passwordError(body.password)
  if (passwordProblem) return json({ error: passwordProblem }, 400)

  // ── AUTHORIZE, on the caller's own client. No service-role client exists yet. ──
  const allowed = await caller.schema(SCHEMA).rpc('fn_can_reset_user_credentials', { p_target_auth_user_id: targetAuthUserId })
  if (allowed.error) return failure('authorize', allowed.error, 503, MSG.unavailable)
  if (allowed.data !== true) return json({ error: MSG.forbidden }, 403)

  // ── Only now does the service-role client exist. ──
  const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
  const admin = createClient(url, service)

  // The target IS the Auth identity the authorization above just approved; confirm it exists (and is not deleted) before touching it.
  const target = await admin.auth.admin.getUserById(targetAuthUserId)
  if (target.error || !target.data?.user) return json({ error: MSG.noLogin }, 400)

  // ⚠️ THE FORCED-CHANGE FLAG LIVES ON auth.users (raw_app_meta_data.must_change_password), SET IN THE SAME CALL AS THE
  //    PASSWORD so the two cannot disagree. app_metadata is writable only with the service-role key (unlike
  //    user_metadata, which the user can edit), it rides in the session's user object, and it is keyed by the Auth UUID --
  //    the client route guard reads it from there (AuthContext 'password-change'). Sent explicitly true OR false: setting a
  //    permanent password must also clear a flag an earlier temporary one left behind.
  const mustChange = body.mustChangePassword === true
  const changed = await admin.auth.admin.updateUserById(targetAuthUserId, { password: body.password, app_metadata: { must_change_password: mustChange } })
  if (changed.error) return failure('update-password', changed.error, 500, MSG.failed)

  // Logs that a reset happened, by whom and when -- never the password itself. Target and actor are Auth UUIDs.
  const audited = await admin.schema(SCHEMA).from('user_activation_event').insert({
    auth_user_id: targetAuthUserId, event_type: 'PASSWORD_SET_BY_ADMIN',
    metadata: { actor_auth_user_id: identity.data.user.id, must_change_password: mustChange },
  })
  // The password HAS changed by this point, so an audit failure cannot be turned into a failed request;
  // it is logged loudly (with the target id, never the password) and surfaced to the caller as a flag.
  if (audited.error) console.error(JSON.stringify({ fn: 'set-user-password', stage: 'audit', targetAuthUserId, actorAuthUserId: identity.data.user.id, detail: audited.error.message }))

  return json({ success: true, audited: !audited.error })
})
