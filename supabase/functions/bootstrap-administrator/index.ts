// Deploy: supabase functions deploy bootstrap-administrator --project-ref <project-ref>
// Requires a BOOTSTRAP_SETUP_TOKEN secret to be set on the project (never committed):
//   supabase secrets set BOOTSTRAP_SETUP_TOKEN=<installer-chosen value>
//
// This is the sole authorization boundary for first-run setup. "No administrator exists yet"
// is NOT treated as authorization here -- every request must present the matching setup token,
// checked before any database read or write. Without the secret configured, bootstrap refuses
// to run at all (fails closed).
//
// Two actions, both requiring { setupToken, action }:
//   'check'    -- returns { initialized, organizations } if the token is valid and setup isn't
//                 already complete. Lets the installer see the active-organization picker
//                 before ever touching auth.users or the admin schema with the register call.
//   'register' -- { setupToken, action: 'register', email, password, firstName, lastName,
//                   displayName, organizationId? | (organizationCode & organizationName &
//                   countryId & stateId & cityId) }
//                 Creates the Auth account via the admin API (this project's bridge
//                 architecture -- see fn_bootstrap_register_administrator's own header for why),
//                 reusing an already-registered account for this email instead of failing (retry
//                 support), then calls fn_bootstrap_register_administrator with the service-role
//                 client. If the database step fails after a FRESH Auth account was created (not
//                 a reused one), that account is deleted again so a failed request never leaves
//                 an orphan behind. On success, returns the RPC's full result: user_id,
//                 organization_id, admin_role_id, full_access_privilege_id, active_interfaces,
//                 grants_existing/added, assignments_existing/added.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.57.4'

/**
 * ⚠️ ADMIN, NOT `druthion_test`. The platform/RBAC tables and their RPCs live in
 *    the `admin` schema after the domain split. Every table and routine this
 *    function touches — organization, app_user, user_creation_request, and the
 *    fn_* routines — is admin-owned.
 *
 * ⚠️ AND THE SCHEMA MUST BE EXPOSED TO PostgREST. An Edge Function reaches the
 *    database through the same Data API a browser does, so a schema that exists
 *    but is not listed under Project Settings → API → Exposed schemas answers
 *    404 — which reads like a missing table, not a missing setting.
 */
const ADMIN_SCHEMA = 'admin'

const CORS_HEADERS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json', ...CORS_HEADERS } })
}

type CheckBody = { action: 'check'; setupToken?: string }
type RegisterBody = {
  action: 'register'
  setupToken?: string
  email?: string
  password?: string
  firstName?: string
  lastName?: string
  displayName?: string
  organizationId?: number
  organizationCode?: string
  organizationName?: string
  countryId?: number
  stateId?: number
  cityId?: number
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: CORS_HEADERS })
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405)

  let body: CheckBody | RegisterBody
  try {
    body = await req.json()
  } catch {
    return json({ error: 'Invalid JSON body' }, 400)
  }

  const expectedToken = Deno.env.get('BOOTSTRAP_SETUP_TOKEN')
  if (!expectedToken) return json({ error: 'Bootstrap is not configured on this server.' }, 503)
  if (!body.setupToken || body.setupToken !== expectedToken) return json({ error: 'Invalid setup access code.' }, 403)

  const supabaseUrl = Deno.env.get('SUPABASE_URL')!
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
  const admin = createClient(supabaseUrl, serviceRoleKey)

  const { data: initialized, error: initError } = await admin.schema(ADMIN_SCHEMA).rpc('fn_platform_initialized')
  if (initError) return json({ error: initError.message }, 500)
  if (initialized) return json({ error: 'Setup has already been completed.' }, 409)

  if (body.action === 'check') {
    const { data: organizations, error: orgError } = await admin
      .schema(ADMIN_SCHEMA)
      .from('organization')
      .select('organization_id, organization_name')
      .eq('status', true)
      .order('organization_name', { ascending: true })
    if (orgError) return json({ error: orgError.message }, 500)
    return json({ initialized: false, organizations })
  }

  if (body.action === 'register') {
    const { email, password, firstName, lastName, displayName, organizationId, organizationCode, organizationName, countryId, stateId, cityId } = body
    if (!email || !password || !firstName || !lastName || !displayName) {
      return json({ error: 'Email, password, first name, last name, and display name are required.' }, 400)
    }
    if (!organizationId && !(organizationCode && organizationName && countryId && stateId && cityId)) {
      return json({ error: 'Select an existing organization or provide the new organization\'s details.' }, 400)
    }

    // Resume support: if this email's Auth account already exists (e.g. a retried request after
    // a prior attempt got partway through), reuse it instead of failing -- the RPC itself
    // decides whether resuming is actually safe (same email, matching or absent app_user link).
    let authUserId: string
    let freshlyCreatedAuthUserId: string | null = null
    const { data: created, error: createError } = await admin.auth.admin.createUser({ email, password, email_confirm: true })
    if (created?.user) {
      authUserId = created.user.id
      freshlyCreatedAuthUserId = created.user.id
    } else if (createError && /already.*registered|already.*exists/i.test(createError.message)) {
      const { data: listData, error: listError } = await admin.auth.admin.listUsers({ perPage: 1000 })
      const existing = listError ? undefined : listData.users.find((u) => u.email?.toLowerCase() === email.toLowerCase())
      if (!existing) return json({ error: createError.message }, 500)
      authUserId = existing.id
    } else {
      return json({ error: createError?.message ?? 'Unable to create the administrator account.' }, 500)
    }

    const { data: result, error: rpcError } = await admin.schema(ADMIN_SCHEMA).rpc('fn_bootstrap_register_administrator', {
      p_auth_user_id: authUserId,
      p_email: email,
      p_organization_id: organizationId ?? null,
      p_organization_code: organizationCode ?? null,
      p_organization_name: organizationName ?? null,
      p_country_id: countryId ?? null,
      p_state_id: stateId ?? null,
      p_city_id: cityId ?? null,
      p_first_name: firstName,
      p_last_name: lastName,
      p_display_name: displayName,
    })
    if (rpcError) {
      // Only clean up an Auth account this exact call created -- never delete one that already
      // existed before this request (e.g. a resumed retry), even if this attempt then failed.
      if (freshlyCreatedAuthUserId) await admin.auth.admin.deleteUser(freshlyCreatedAuthUserId).catch(() => undefined)
      return json({ error: rpcError.message }, 500)
    }

    return json({ success: true, ...result })
  }

  return json({ error: 'Unknown action.' }, 400)
})
