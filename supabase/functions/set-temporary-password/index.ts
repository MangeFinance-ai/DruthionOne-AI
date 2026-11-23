// Compatibility name only. This is no longer a temporary-password endpoint.
// It accepts an activation token and lets its holder set their own password. The invitation belongs to an AUTH identity (user_invitation.auth_user_id); the person shown on the
// activation screen is that identity's canonical employee record.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.57.4'
const SCHEMA = 'admin'
const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type', 'Access-Control-Allow-Methods': 'POST, OPTIONS' }
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } })
const digest = async (v: string) => Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(v)))).map((b) => b.toString(16).padStart(2, '0')).join('')
const passwordError = (v: unknown) => typeof v !== 'string' || v.length < 6 || !/[a-z]/i.test(v) || !/\d/.test(v) ? 'Use at least 6 characters including a letter and a number.' : null

type InvitationRow = {
  user_invitation_id: number
  auth_user_id: string
  expires_at: string
  opened_at: string | null
  used_at: string | null
  cancelled_at: string | null
  superseded_at: string | null
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors }); if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405)
  let body: { action?: 'validate' | 'activate'; token?: string; password?: string }; try { body = await req.json() } catch { return json({ error: 'Invalid JSON body' }, 400) }
  if (!body.token || !['validate', 'activate'].includes(body.action ?? '')) return json({ error: 'Invalid activation request.' }, 400)
  const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!)
  const found = await admin.schema(SCHEMA).from('user_invitation').select('user_invitation_id,auth_user_id,expires_at,opened_at,used_at,cancelled_at,superseded_at').eq('token_hash', await digest(body.token)).maybeSingle()
  const invitation = found.data as InvitationRow | null
  // Deliberately generic except for an already-used token. This keeps validation from becoming
  // an account-enumeration oracle while giving a legitimate old-link recipient a useful next step.
  if (!invitation) return json({ error: 'This activation link is invalid or no longer available.' }, 400)
  if (invitation.used_at) return json({ error: 'This activation link has already been used. Please use the Sign In page.' }, 409)
  const login = await admin.auth.admin.getUserById(invitation.auth_user_id)
  const loginUser = login.data?.user
  const usable = Boolean(loginUser && loginUser.email && !(loginUser.banned_until && new Date(loginUser.banned_until) > new Date()))
  if (invitation.cancelled_at || invitation.superseded_at || new Date(invitation.expires_at) <= new Date() || !usable) return json({ error: 'This activation link is invalid or no longer available.' }, 400)
  if (body.action === 'validate') {
    const opened = invitation.opened_at ?? new Date().toISOString()
    if (!invitation.opened_at) await admin.schema(SCHEMA).from('user_invitation').update({ opened_at: opened }).eq('user_invitation_id', invitation.user_invitation_id).is('opened_at', null)
    await admin.schema(SCHEMA).from('user_activation_event').insert({ auth_user_id: invitation.auth_user_id, event_type: 'INVITATION_OPENED' })
    const employee = await admin.schema('wfo').from('wfo_employee').select('first_name,last_name,employee_number,organization_id').eq('auth_user_id', invitation.auth_user_id).order('created_at', { ascending: true }).limit(1).maybeSingle()
    const organization = employee.data ? await admin.schema(SCHEMA).from('organization').select('organization_name').eq('organization_id', employee.data.organization_id).maybeSingle() : null
    return json({ employeeNumber: employee.data?.employee_number ?? '', loginEmail: loginUser!.email, firstName: employee.data?.first_name ?? '', lastName: employee.data?.last_name ?? '', organization: organization?.data?.organization_name ?? '' })
  }
  const invalid = passwordError(body.password); if (invalid) return json({ error: invalid }, 400)
  // `expires_at` is the configured invitation policy. Do not invent a second, click-time
  // expiry: opening a valid link in one tab must not make an otherwise valid invitation fail ten
  // minutes later in another tab. Replay protection remains the conditional claim below.
  // Claim the invitation first. The conditional update is the concurrency gate: a second tab
  // cannot win after this point and the token is never a normal authenticated session.
  const claim = await admin.schema(SCHEMA).from('user_invitation').update({ used_at: new Date().toISOString() }).eq('user_invitation_id', invitation.user_invitation_id).is('used_at', null).select('user_invitation_id').maybeSingle()
  if (claim.error || !claim.data) return json({ error: 'This activation link has already been used. Please use the Sign In page.' }, 409)
  const changed = await admin.auth.admin.updateUserById(invitation.auth_user_id, { password: body.password })
  if (changed.error) {
    // The claim and the password change are two calls (Auth admin is HTTP, not SQL), so they cannot share a transaction. If the password was NOT changed, hand the link back
    // rather than burn it: this request won the claim above, so no other request can be using the link.
    await admin.schema(SCHEMA).from('user_invitation').update({ used_at: null }).eq('user_invitation_id', invitation.user_invitation_id).not('used_at', 'is', null)
    return json({ error: 'Unable to activate the account. Contact support.' }, 500)
  }
  await admin.schema(SCHEMA).from('user_creation_request').update({ status: 'Activated' }).eq('created_auth_user_id', invitation.auth_user_id).eq('status', 'Invitation Sent')
  await admin.schema(SCHEMA).from('user_activation_event').insert({ auth_user_id: invitation.auth_user_id, event_type: 'ACTIVATED' })
  return json({ success: true })
})
