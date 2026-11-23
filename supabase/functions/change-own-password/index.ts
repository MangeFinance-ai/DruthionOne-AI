// A signed-in user replaces a TEMPORARY password -- the ONLY way the forced-change flag is ever cleared.
//
// THE FLAG. `auth.users.raw_app_meta_data.must_change_password` (exposed to the app as `user.app_metadata`). It is set by
// the functions that set a password FOR someone (set-user-password, onboard-organization, provision-employee), in the SAME
// call as the password. app_metadata is writable only with the service-role key; user_metadata, by contrast, is editable
// by the user themselves and is therefore NEVER read for this. The route guard (AuthContext status 'password-change')
// reads the flag from the session's user object, so it is keyed by the Auth UUID and works for an account that has no
// profile or employee record at all.
//
// ⚠️ WHY THIS IS A FUNCTION AND NOT supabase.auth.updateUser. The client cannot clear app_metadata. If the browser
//    changed the password itself and then asked something to clear the flag, the second step could be called without the
//    first. Here ONE service-role call does both, so "flag cleared" implies "password replaced".
// ⚠️ IT ACTS ONLY ON THE CALLER. There is no user id in the request; the target is the id of the verified JWT
//    (auth.getUser asks the Auth server, it does not trust the token's own claims). Nothing here can touch anyone else.
// ⚠️ IT WORKS ONLY WHILE THE FLAG IS SET. Otherwise it answers 409 and does nothing, so it is not a second, weaker way to
//    change a password that Supabase Auth would otherwise ask the user to re-authenticate for.
// ⚠️ AUTHENTICATION RUNS FIRST; the service-role client is not even constructed for an unauthenticated, unflagged or
//    weak-password request. The password is never stored, logged or echoed; Auth error text is never returned (it goes to
//    the log under a `correlation_id` the caller can quote).
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.57.4'

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } })

// Mirrors set-user-password's own rule -- one password policy, not several.
const weakPassword = (v: unknown) => typeof v !== 'string' || v.length < 6 || !/[a-z]/i.test(v) || !/\d/.test(v)

const MSG = {
  session: 'Your session is not valid. Sign in again.',
  notRequired: 'No password change is required for this account.',
  password: 'Use at least 6 characters including a letter and a number.',
  failed: 'Your password could not be changed. Try again.',
} as const

function failure(stage: string, detail: unknown, status: number, error: string) {
  const correlationId = crypto.randomUUID()
  console.error(JSON.stringify({ fn: 'change-own-password', stage, correlation_id: correlationId, detail: String((detail as { message?: string })?.message ?? detail) }))
  return json({ error: error, correlation_id: correlationId }, status)
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors })
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405)

  const auth = req.headers.get('Authorization')
  if (!auth) return json({ error: 'Missing Authorization header' }, 401)

  let body: { password?: unknown }
  try {
    body = await req.json()
  } catch {
    return json({ error: 'Invalid JSON body' }, 400)
  }

  const url = Deno.env.get('SUPABASE_URL')!
  const anon = Deno.env.get('SUPABASE_ANON_KEY')!

  // ── AUTHENTICATE on the caller's own client. No service-role client exists yet. ──
  const caller = createClient(url, anon, { global: { headers: { Authorization: auth } } })
  const identity = await caller.auth.getUser()
  const user = identity.data.user
  if (!user) return json({ error: MSG.session }, 401)

  // The flag, as the Auth server reports it. app_metadata only: user_metadata is user-editable and never consulted.
  if ((user.app_metadata as { must_change_password?: unknown } | undefined)?.must_change_password !== true) {
    return json({ error: MSG.notRequired }, 409)
  }
  if (weakPassword(body.password)) return json({ error: MSG.password }, 400)

  // ── Only now does the service-role client exist. ──
  const admin = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!)
  const changed = await admin.auth.admin.updateUserById(user.id, {
    password: body.password as string,
    app_metadata: { must_change_password: false },
  })
  if (changed.error) return failure('update-password', changed.error, 500, MSG.failed)

  return json({ success: true })
})
