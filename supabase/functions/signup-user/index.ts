// Deploy: supabase functions deploy signup-user --project-ref <project-ref>
//
// Public, repeatable self-service signup -- unlike bootstrap-administrator (one-time, setup-token
// gated, locks forever after first use), this runs for every new visitor and never locks. It only
// creates the Auth account and the app_user row; it deliberately does NOT create an organization
// -- that is fn_complete_organization_onboarding, called directly by the client once the new user
// has a real session (see SignUpPage.tsx / OrganizationSetupPage.tsx).
//
// Uses the Admin API (service-role client) to create the Auth account with email_confirm: true,
// exactly like bootstrap-administrator, so the frontend can sign the new user in immediately
// afterward without an email-confirmation round trip. If fn_signup_register_user then fails, a
// FRESHLY created Auth account is deleted again so a failed request never leaves an orphan
// auth.users row with no matching app_user behind -- an account that already existed (a retried
// request) is never deleted, even if this attempt then fails.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.57.4'

/**
 * ⚠️ ADMIN, NOT `druthion_test`. `fn_signup_register_user` is one of the 24
 *    routines `seeds/schema_admin_tables_creation.sql` relocates, and all 24 go
 *    to `admin`. This function was added after the first pass of the schema
 *    rewrite and still pointed at the old schema.
 *
 * ⚠️ AND THE SCHEMA MUST BE EXPOSED TO PostgREST. An Edge Function reaches the
 *    database through the same Data API a browser does, so a schema that exists
 *    but is not listed under Project Settings → API → Exposed schemas answers
 *    404 — which reads like a missing function, not a missing setting.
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

type SignUpBody = {
  email?: string
  password?: string
  firstName?: string
  lastName?: string
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: CORS_HEADERS })
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405)

  let body: SignUpBody
  try {
    body = await req.json()
  } catch {
    return json({ error: 'Invalid JSON body' }, 400)
  }

  const email = body.email?.trim()
  const password = body.password
  const firstName = body.firstName?.trim()
  const lastName = body.lastName?.trim()
  if (!email || !password || !firstName || !lastName) {
    return json({ error: 'First name, last name, business email, and password are required.' }, 400)
  }
  if (password.length < 6) {
    return json({ error: 'Password must be at least 6 characters.' }, 400)
  }

  const supabaseUrl = Deno.env.get('SUPABASE_URL')!
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
  const admin = createClient(supabaseUrl, serviceRoleKey)

  // Resume support, same reasoning as bootstrap-administrator: if this email's Auth account
  // already exists (a retried request after a prior attempt got partway through), reuse it
  // instead of failing -- fn_signup_register_user itself refuses if an app_user row already
  // exists for that identity, so resuming is never a way to double-register.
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
    return json({ error: createError?.message ?? 'Unable to create the account.' }, 500)
  }

  const { data: userId, error: rpcError } = await admin.schema(ADMIN_SCHEMA).rpc('fn_signup_register_user', {
    p_auth_user_id: authUserId,
    p_email: email,
    p_first_name: firstName,
    p_last_name: lastName,
  })
  if (rpcError) {
    if (freshlyCreatedAuthUserId) await admin.auth.admin.deleteUser(freshlyCreatedAuthUserId).catch(() => undefined)
    return json({ error: rpcError.message }, 500)
  }

  return json({ success: true, user_id: userId })
})
