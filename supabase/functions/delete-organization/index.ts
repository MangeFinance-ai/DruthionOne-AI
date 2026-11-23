// Layer 2 of permanent organization deletion: Supabase Auth identity cleanup, after
// the database side has already committed.
//
// ⚠️ ORDER IS REVERSED FROM create-app-user/onboard-organization ON PURPOSE. There,
//    the Auth identity is minted FIRST because the database step can still be rolled
//    back if it fails, but an already-created Auth user cannot be "un-created" by a
//    Postgres ROLLBACK. Here, the database cascade is the irreversible-in-the-database
//    step and runs FIRST, entirely inside its own transaction -- if it raises, nothing
//    in the database changed and this function never touches Auth at all. Only once
//    that transaction has committed does this function delete the now-orphaned
//    auth.users rows it names, which is an external system this function cannot wrap
//    in the same transaction and cannot roll back.
//
// ⚠️ 20260930362000: CALLS admin.fn_request_organization_deletion, NOT
//    admin.fn_delete_organization_cascade DIRECTLY. The request function is the one
//    orchestration entry point (it re-verifies root-context, computes the impact, and
//    only then delegates to the cascade primitive) -- this Edge Function, the sole
//    caller the browser ever reaches, must never call the internal cascade function
//    itself. force_cascade_with_business_data is always true here: this endpoint IS
//    the explicit "delete organization and entire subtree" action the UI already
//    gated behind root+provider-context, a typed confirmation and a checkbox -- the
//    ordinary, non-cascade delete (a plain table DELETE, refused by its own FK
//    constraint for a parent) is a separate, unchanged code path this function is
//    never involved in.
//
// ⚠️ A FAILED AUTH DELETE IS REPORTED, NEVER SWALLOWED. Every attempt (success or
//    failure) is written back to admin.organization_deletion_manifest via
//    fn_record_auth_cleanup_result, so "the organization is gone but this login
//    identity could not be removed automatically" is a fact on permanent record, not
//    a silently dangling account with no application to sign in to.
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

type Body = {
  organizationId?: number
  confirmation?: string
  reason?: string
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
  if (!body.organizationId || !body.confirmation || !body.reason) {
    return json({ error: 'organizationId, confirmation, and reason are required.' }, 400)
  }

  const url = Deno.env.get('SUPABASE_URL')!
  const anon = Deno.env.get('SUPABASE_ANON_KEY')!
  const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!

  const caller = createClient(url, anon, { global: { headers: { Authorization: auth } } })
  const identity = await caller.auth.getUser()
  if (!identity.data.user) return json({ error: 'Your session is not valid. Sign in again.' }, 401)
  // A session that must still change its temporary password may do nothing else (see _shared/session-guard.ts). Refused before any service-role client exists.
  if (mustChangePassword(identity.data.user, auth)) return json({ error: PASSWORD_CHANGE_REQUIRED }, 403)

  // ── LAYER 1: the database cascade, one transaction, the caller's own token, via the
  //    orchestration gate (20260930357000) -- never the internal cascade function directly ──
  const result = await caller.schema(SCHEMA).rpc('fn_request_organization_deletion', {
    p_organization_id: body.organizationId,
    p_confirmation: body.confirmation,
    p_reason: body.reason,
    p_force_cascade_with_business_data: true,
  })
  if (result.error) {
    return json({ error: result.error.message }, 400)
  }

  const payload = result.data as {
    manifest_id: number
    auth_user_ids_to_delete: string[]
    organization_id: number
    organization_code: string
    organization_name: string
    descendant_organization_ids: number[]
    counts: Record<string, number>
  }

  // ── LAYER 2: Auth identity cleanup, best-effort, every outcome recorded ──
  const admin = createClient(url, service)
  const cleanupResults: { auth_user_id: string; deleted: boolean; error?: string }[] = []
  for (const authUserId of payload.auth_user_ids_to_delete ?? []) {
    const deleted = await admin.auth.admin.deleteUser(authUserId)
    cleanupResults.push(
      deleted.error
        ? { auth_user_id: authUserId, deleted: false, error: deleted.error.message }
        : { auth_user_id: authUserId, deleted: true },
    )
  }

  const recorded = await caller.schema(SCHEMA).rpc('fn_record_auth_cleanup_result', {
    p_manifest_id: payload.manifest_id,
    p_results: cleanupResults,
  })

  const failedCount = cleanupResults.filter((r) => !r.deleted).length

  return json({
    success: true,
    ...payload,
    auth_cleanup: cleanupResults,
    auth_cleanup_failures: failedCount,
    auth_cleanup_recorded: !recorded.error,
  })
})
