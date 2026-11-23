// Request provisioning, server side -- and the invitation sender.
//
// ⚠️ THE ORDER (approved). Nothing is created in the database before its Auth identity exists:
//
//      1  a user creation request is submitted WITHOUT an Auth user
//      2  an authorized administrator approves it
//      3  THIS function creates the Auth user                     (action 'provision', Layer 1)
//      4  the same authorized workflow calls ONE transactional RPC  (fn_provision_app_user_from_request)
//      5  that RPC creates the profile (with its Auth UUID), the ACTIVE PRIMARY membership, any further
//         memberships, the requested roles, links the requesting employee, and only then marks the request
//         Provisioned. Any failure rolls ALL of it back: no app_user, membership, employee link or partial grant.
//      6  only AFTER that transaction commits does this function send the invitation email
//
//    The old order (an RPC that created an app_user with an organization BEFORE any Auth user or primary membership
//    existed, then this function minting the Auth user later) is retired.
//
// ⚠️ AUTHORIZATION RUNS FIRST, ON THE CALLER'S OWN JWT: only a confirmed System Administrator, checked before the
//    service-role client is constructed. The RPC re-checks it in Postgres; this is not the only gate.
//
// ⚠️ A FAILURE AFTER THE AUTH USER WAS MINTED DELETES THAT AUTH USER (only the one minted by this call). Postgres has
//    already rolled back its side. If even the delete fails it is logged with the id -- never returned -- and the
//    caller is told it needs attention. A failure of the EMAIL after a committed provisioning does NOT undo the
//    provisioning: the request stays Provisioned and "Send invitation" retries the email.
//
// ⚠️ NEVER REUSES AN EXISTING AUTH IDENTITY. An email that already belongs to an Auth user (or a profile) is refused
//    with one deliberate message; linking a request to an account nobody proved control of is an account takeover.
//
// ⚠️ ERRORS DO NOT ENUMERATE AND DO NOT ECHO DATABASE TEXT; the detail goes to the log under a `correlation_id`.
//
// Actions:  'provision' (default; body {requestId}) | 'send' (body {requestId, appUserId}) | 'cancel' (+ action).
// The invitation secret is hashed before persistence and is never returned to the browser or written to logs.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.57.4'
import { mustChangePassword, PASSWORD_CHANGE_REQUIRED } from '../_shared/session-guard.ts'

const SCHEMA = 'admin'
const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type', 'Access-Control-Allow-Methods': 'POST, OPTIONS' }
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } })
const secret = () => crypto.getRandomValues(new Uint8Array(32)).reduce((s, b) => s + b.toString(16).padStart(2, '0'), '')
const digest = async (value: string) => Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(value)))).map((b) => b.toString(16).padStart(2, '0')).join('')

// ⚠️ EVERY VALUE INTERPOLATED INTO THE EMAIL HTML IS ESCAPED. display_name, email and user_code are typed by
//    whoever submitted the user-creation request, not by the recipient or by us: unescaped, a display name like
//    `<a href="https://evil">Reset your password</a>` becomes a working phishing link inside a genuine email
//    sent from our own domain. The link and the support address are escaped as well (attribute context), so
//    nothing here depends on the current shape of a server-built value staying safe.
const esc = (v: unknown) =>
  String(v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;')

async function deliver(to: string, link: string, user: { display_name: string; email: string; user_code: string }, expires: string, resent: boolean) {
  const key = Deno.env.get('RESEND_API_KEY'), from = Deno.env.get('INVITATION_FROM_EMAIL')
  if (!key || !from) throw new Error('Invitation email is not configured.')
  const subject = resent ? 'Your Druthion One activation link was resent' : 'Activate your Druthion One account'
  const html = `<p>Hello ${esc(user.display_name)},</p><p>You have been invited to Druthion One.</p><p>Assigned login email: <strong>${esc(user.email)}</strong><br>User code: <strong>${esc(user.user_code)}</strong><br>Expires: ${esc(new Date(expires).toUTCString())}</p><p><a href="${esc(link)}">Activate account</a></p><p>This link is single-use. Do not forward it. Support: ${esc(Deno.env.get('SUPPORT_EMAIL') ?? 'your administrator')}.</p>`
  const response = await fetch('https://api.resend.com/emails', { method: 'POST', headers: { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' }, body: JSON.stringify({ from, to: [to], subject, html }) })
  if (!response.ok) throw new Error('Invitation email could not be delivered.')
}

const MSG = {
  session: 'Your session is not valid. Sign in again.',
  forbidden: 'Only a confirmed System Administrator may provision users or send invitations.',
  unavailable: 'Authorization could not be checked. Try again.',
  input: 'A valid request is required.',
  notReady: 'This request is not ready for that action.',
  emailUnavailable: 'That email address cannot be used for a new account.',
  identity: 'The login identity could not be created. Try again.',
  provision: 'The user could not be provisioned. Nothing was saved; check the request and try again.',
  cleanup: 'The user could not be provisioned and needs administrator attention.',
  deliveredLater: 'The profile was created, but the invitation could not be sent. Use "Send invitation" to retry.',
  delivery: 'The invitation could not be sent. Try again.',
  noLogin: 'This account has no login identity yet. Provision it again from the request.',
  siteMissing: 'Invitation link configuration is missing.',
} as const

// Facts the administrator legitimately needs from a failed provisioning. Everything else is generic.
const ALLOWED: [RegExp, string][] = [
  [/not provisioned to this organization|cannot be assigned|is not enabled for organization|not an active member|do not have permission to assign access/i, 'A requested application or role is not available in the requested organization.'],
  [/requesting employee was not found/i, 'The employee this request was raised for is no longer available to link.'],
  [/already linked to an app user|already exists/i, MSG.emailUnavailable],
]

const isId = (v: unknown): v is number => typeof v === 'number' && Number.isInteger(v) && v > 0

function failure(stage: string, detail: unknown, status: number, error: string, extra: Record<string, unknown> = {}) {
  const correlationId = crypto.randomUUID()
  console.error(JSON.stringify({ fn: 'provision-app-user', stage, correlation_id: correlationId, detail: String((detail as { message?: string })?.message ?? detail), ...extra }))
  return json({ error, correlation_id: correlationId, ...extra.public as object }, status)
}

type Body = { requestId?: number; appUserId?: number; action?: 'provision' | 'send' | 'cancel' }
type InvitedUser = { user_id: number; email: string; invitation_email: string | null; display_name: string; user_code: string }

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: cors })
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405)
  const auth = req.headers.get('Authorization')
  if (!auth) return json({ error: 'Missing Authorization header' }, 401)
  let body: Body
  try { body = await req.json() } catch { return json({ error: 'Invalid JSON body' }, 400) }

  const url = Deno.env.get('SUPABASE_URL')!, anon = Deno.env.get('SUPABASE_ANON_KEY')!
  const caller = createClient(url, anon, { global: { headers: { Authorization: auth } } })
  const identity = await caller.auth.getUser()
  if (!identity.data.user) return json({ error: MSG.session }, 401)
  // A session that must still change its temporary password may do nothing else (see _shared/session-guard.ts). Refused before any service-role client exists.
  if (mustChangePassword(identity.data.user, auth)) return json({ error: PASSWORD_CHANGE_REQUIRED }, 403)

  const action = body.action ?? (body.appUserId ? 'send' : 'provision')
  if (!isId(body.requestId) || !['provision', 'send', 'cancel'].includes(action) || (action !== 'provision' && !isId(body.appUserId))) return json({ error: MSG.input }, 400)
  const requestId = body.requestId

  const isAdmin = await caller.schema(SCHEMA).rpc('fn_is_confirmed_administrator')
  if (isAdmin.error) return failure('authorize', isAdmin.error, 503, MSG.unavailable)
  if (isAdmin.data !== true) return json({ error: MSG.forbidden }, 403)

  // ── Only now does the service-role client exist. ──
  const admin = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!)

  // ── Invitation, shared by 'provision' (after commit) and 'send'. Returns null on success, or a public failure. ──
  async function invite(user: InvitedUser, resent: boolean): Promise<Response | { expiresAt: string }> {
    const site = Deno.env.get('SITE_URL')
    if (!site) return failure('site', 'SITE_URL is not configured', 500, MSG.siteMissing)
    const raw = secret(), expires = new Date(Date.now() + 86400000).toISOString()
    await admin.schema(SCHEMA).from('user_invitation').update({ superseded_at: new Date().toISOString() }).eq('app_user_id', user.user_id).is('used_at', null).is('cancelled_at', null).is('superseded_at', null)
    const created = await admin.schema(SCHEMA).from('user_invitation').insert({ app_user_id: user.user_id, token_hash: await digest(raw), expires_at: expires })
    if (created.error) return failure('invitation-insert', created.error, 500, MSG.delivery)
    try { await deliver(user.invitation_email ?? user.email, `${site}/activate?token=${raw}`, user, expires, resent) } catch (e) { return failure('deliver', e, 502, MSG.delivery) }
    await admin.schema(SCHEMA).from('app_user').update({ account_state: 'PENDING_ACTIVATION', invitation_sent_at: new Date().toISOString(), invitation_expires_at: expires }).eq('user_id', user.user_id)
    const marked = await admin.schema(SCHEMA).from('user_creation_request').update({ status: 'Invitation Sent', invitation_sent_at: new Date().toISOString(), invitation_expires_at: expires, invitation_cancelled_at: null }).eq('user_creation_request_id', requestId)
    if (marked.error) console.error(JSON.stringify({ fn: 'provision-app-user', stage: 'mark-invitation-sent', detail: marked.error.message }))
    await admin.schema(SCHEMA).from('user_activation_event').insert({ app_user_id: user.user_id, event_type: resent ? 'INVITATION_RESENT' : 'INVITATION_CREATED' })
    return { expiresAt: expires }
  }

  // ═════════════════════════════════════════════════════════════════════════════════════════════
  if (action === 'provision') {
    const request = await admin.schema(SCHEMA).from('user_creation_request').select('status,work_email,personal_email').eq('user_creation_request_id', requestId).maybeSingle()
    if (request.error) return failure('read-request', request.error, 500, MSG.provision)
    if (!request.data || request.data.status !== 'Approved') return json({ error: MSG.notReady }, 400)
    // The SAME rule the RPC applies: the request's work email if given, else its personal email.
    const loginEmail = String(request.data.work_email?.trim() || request.data.personal_email).trim().toLowerCase()

    const existing = await admin.schema(SCHEMA).from('app_user').select('user_id').eq('email', loginEmail).maybeSingle()
    if (existing.error) return failure('duplicate-check', existing.error, 500, MSG.identity)
    if (existing.data) return json({ error: MSG.emailUnavailable }, 409)

    // ── LAYER 1: the Auth user, BEFORE anything exists in the database. Never a reused identity. ──
    const made = await admin.auth.admin.createUser({ email: loginEmail, password: secret(), email_confirm: true })
    if (made.error || !made.data.user) {
      if (/already.*(registered|exists)/i.test(made.error?.message ?? '')) return json({ error: MSG.emailUnavailable }, 409)
      return failure('create-auth-user', made.error ?? 'no user returned', 502, MSG.identity)
    }
    const authUserId = made.data.user.id

    // ── LAYER 2: one transaction, the administrator's own token ──
    const provisioned = await caller.schema(SCHEMA).rpc('fn_provision_app_user_from_request', { p_request_id: requestId, p_auth_user_id: authUserId })
    if (provisioned.error) {
      const cleanup = await admin.auth.admin.deleteUser(authUserId)
      if (cleanup.error) return failure('provision-and-cleanup', provisioned.error, 500, MSG.cleanup, { orphanedAuthUserId: authUserId, cleanupError: cleanup.error.message })
      const known = ALLOWED.find(([re]) => re.test(provisioned.error.message ?? ''))
      return failure('provision', provisioned.error, known && known[1] === MSG.emailUnavailable ? 409 : 400, known ? known[1] : MSG.provision)
    }
    const result = provisioned.data as { app_user_id: number; email: string; roles_granted?: number; employee_linked?: boolean }

    // ── LAYER 3: the invitation, only AFTER the transaction committed ──
    const profile = await admin.schema(SCHEMA).from('app_user').select('user_id,email,invitation_email,display_name,user_code').eq('user_id', result.app_user_id).maybeSingle()
    if (profile.error || !profile.data) return failure('read-profile', profile.error ?? 'profile missing', 502, MSG.deliveredLater, { public: { provisioned: true, app_user_id: result.app_user_id } })
    const sent = await invite(profile.data as InvitedUser, false)
    if (sent instanceof Response) {
      // Provisioning committed; only the email failed. Do NOT undo anything -- "Send invitation" retries it.
      return json({ error: MSG.deliveredLater, provisioned: true, app_user_id: result.app_user_id, email: result.email }, 502)
    }
    return json({ success: true, provisioned: true, app_user_id: result.app_user_id, email: result.email, roles_granted: result.roles_granted ?? 0, employee_linked: result.employee_linked ?? false, expiresAt: sent.expiresAt })
  }

  // ═════════════════════════════════════════════════════════════════════════════════════════════
  const request = await admin.schema(SCHEMA).from('user_creation_request').select('status,created_app_user_id').eq('user_creation_request_id', requestId).maybeSingle()
  if (request.error) return failure('read-request', request.error, 500, MSG.delivery)
  if (!request.data || request.data.created_app_user_id !== body.appUserId || !['Provisioned', 'Invitation Sent'].includes(request.data.status)) return json({ error: MSG.notReady }, 400)
  const lookup = await admin.schema(SCHEMA).from('app_user').select('user_id,auth_user_id,email,invitation_email,display_name,user_code,status').eq('user_id', body.appUserId).maybeSingle()
  if (lookup.error) return failure('read-profile', lookup.error, 500, MSG.delivery)
  const user = lookup.data
  if (!user || !user.status) return json({ error: MSG.notReady }, 400)
  // No Auth identity is EVER minted here any more (that is now step 3 of provisioning). A profile without one is a
  // legacy row created by the retired flow and must be re-provisioned, not silently patched.
  if (!user.auth_user_id) return json({ error: MSG.noLogin }, 409)

  if (action === 'cancel') {
    const now = new Date().toISOString()
    await admin.schema(SCHEMA).from('user_invitation').update({ cancelled_at: now }).eq('app_user_id', user.user_id).is('used_at', null).is('cancelled_at', null).is('superseded_at', null)
    const marked = await admin.schema(SCHEMA).from('user_creation_request').update({ status: 'Invitation Cancelled', invitation_cancelled_at: now }).eq('user_creation_request_id', requestId)
    // The invitation is cancelled either way. A refusal here is a live schema conflict (two CHECK constraints on
    // user_creation_request.status disagree about 'Invitation Cancelled'); it is logged and reported, not hidden.
    if (marked.error) console.error(JSON.stringify({ fn: 'provision-app-user', stage: 'mark-cancelled', detail: marked.error.message }))
    await admin.schema(SCHEMA).from('user_activation_event').insert({ app_user_id: user.user_id, event_type: 'INVITATION_CANCELLED' })
    return json({ success: true, statusUpdated: !marked.error })
  }

  const sent = await invite(user as InvitedUser, request.data.status === 'Invitation Sent')
  if (sent instanceof Response) return sent
  return json({ success: true, expiresAt: sent.expiresAt })
})
