// Administration Hub → Integrations: connect, re-test and disconnect an organization's own
// Google, Outlook (Microsoft 365), Stripe, Twilio and Mapbox accounts, and start the Google or
// Microsoft consent screen.
//
// POST { action, organizationId, provider, credentials?, returnOrigin? }
//   connect      STRIPE { secretKey } | MAPBOX { publicToken }
//                | TWILIO { accountSid, apiKeySid?, secret }      needs UPDATE on INTEGRATIONS
//   oauth_start  GOOGLE | OUTLOOK, returnOrigin                    needs UPDATE; answers { authorizeUrl }
//   test         any connected provider                            needs UPDATE
//   disconnect   any provider                                      needs DELETE
//
// DEPLOY WITH JWT VERIFICATION ON (the default): it is only ever called by a signed-in user
// through supabase.functions.invoke, and the platform check accepts this project's signing keys.
// The handler still verifies the caller itself (below); the platform check is defence in depth.
//
// ⚠️ AUTHENTICATION AND AUTHORIZATION RUN FIRST, ON THE CALLER'S OWN TOKEN. The caller is
//    the user the Auth server returns (auth.getUser, not the token's claims); a session that
//    must change its temporary password is refused; and the privilege is asked of the
//    database, for THIS organization, with admin.fn_has_interface_privilege_in_org. Only
//    then is the service-role client constructed — it is needed because the functions that
//    store and decrypt credentials are executable by service_role alone (admin_03).
// ⚠️ A CREDENTIAL IS STORED ONLY AFTER THE PROVIDER ACCEPTED IT (_shared/integrations.ts),
//    and it never leaves this function again: not in a response, not in a log line. Errors
//    from the database go to the log under a correlation id the administrator can quote.
// ⚠️ A PROVIDER THAT CANNOT BE REACHED CHANGES NOTHING. Connect answers 502 and stores
//    nothing; a re-test answers 502 and leaves the recorded status as it was, so a network
//    blip never marks a working connection as broken.
// ⚠️ MICROSOFT ROTATES REFRESH TOKENS. A successful Outlook re-test answers with a new refresh
//    token; it is written back to Vault (fn_integration_rotate_secret, admin_04) BEFORE the
//    result is recorded. If that write fails the old token is still valid, so the re-test still
//    reports success — the failure is only logged.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.57.4'
import { mustChangePassword, PASSWORD_CHANGE_REQUIRED } from '../_shared/session-guard.ts'
import {
  allowedOrigins, checkMapbox, checkOAuth, checkStripe, checkTwilio, hintOf, isOAuthProvider,
  MAPBOX_PUBLIC_TOKEN, MAPBOX_SECRET_TOKEN, oauthAuthorizeUrl, oauthClient, oauthRevoke, pkceChallenge, PROVIDERS,
  ProviderUnavailable, randomToken, sha256Hex, STRIPE_KEY, TWILIO_ACCOUNT_SID, TWILIO_API_KEY_SID, TWILIO_SECRET,
  type CheckResult, type OAuthProviderCode, type ProviderCode, type TwilioCredentials,
} from '../_shared/integrations.ts'

const SCHEMA = 'admin'
const INTERFACE = 'INTEGRATIONS'

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } })

const NAMES: Record<ProviderCode, string> = { GOOGLE: 'Google', STRIPE: 'Stripe', MAPBOX: 'Mapbox', OUTLOOK: 'Microsoft', TWILIO: 'Twilio' }

export const MSG = {
  session: 'Your session is not valid. Sign in again.',
  forbidden: 'You do not have permission to manage integrations in this organization.',
  request: 'The request was not valid.',
  stripeKey: 'Enter a Stripe secret key (sk_…) or restricted key (rk_…). A publishable key (pk_…) cannot be used.',
  mapboxSecret: 'That is a secret token. Use a public token that starts with pk.: it will be used in the browser to show maps.',
  mapboxToken: 'Enter a Mapbox public token. It starts with pk.',
  twilioAccount: 'Enter the Twilio Account SID. It starts with AC followed by 32 characters.',
  twilioKey: 'The API Key SID starts with SK followed by 32 characters. Leave it empty to use the Auth Token.',
  twilioSecret: 'Enter the Auth Token (or the API key secret): 32 letters and digits.',
  notConnected: 'This integration is not connected.',
  notSetUp: (p: OAuthProviderCode) => `${NAMES[p]} sign-in is not set up for this platform yet. Ask the platform administrator to configure the ${NAMES[p]} OAuth client.`,
  origin: (p: OAuthProviderCode) => `This app address is not allowed to connect ${NAMES[p]}. Ask the platform administrator to add it.`,
  unreachable: (p: ProviderCode) => `${NAMES[p]} could not be reached. Nothing was changed; try again in a moment.`,
  failed: 'The integration could not be saved. Try again.',
} as const

type Action = 'connect' | 'oauth_start' | 'test' | 'disconnect'
interface Body {
  action?: unknown
  organizationId?: unknown
  provider?: unknown
  credentials?: { secretKey?: unknown; publicToken?: unknown; accountSid?: unknown; apiKeySid?: unknown; secret?: unknown } | null
  returnOrigin?: unknown
}

function failure(stage: string, detail: unknown, status = 500, error: string = MSG.failed) {
  const correlationId = crypto.randomUUID()
  console.error(JSON.stringify({ fn: 'manage-integration', stage, correlation_id: correlationId, detail: String((detail as { message?: string })?.message ?? detail) }))
  return json({ error, correlation_id: correlationId }, status)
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

  // ── The request's shape, before anyone is asked anything ──
  const action = body.action as Action
  const provider = body.provider as ProviderCode
  const organizationId = body.organizationId
  if (!['connect', 'oauth_start', 'test', 'disconnect'].includes(action as string)) return json({ error: MSG.request }, 400)
  if (!PROVIDERS.includes(provider)) return json({ error: MSG.request }, 400)
  if (typeof organizationId !== 'number' || !Number.isSafeInteger(organizationId) || organizationId <= 0) return json({ error: MSG.request }, 400)
  if (action === 'connect' && isOAuthProvider(provider)) return json({ error: MSG.request }, 400)  // OAuth providers connect through oauth_start
  if (action === 'oauth_start' && !isOAuthProvider(provider)) return json({ error: MSG.request }, 400)

  const str = (v: unknown) => (typeof v === 'string' ? v.trim() : '')
  let credential: string | null = null
  let twilio: TwilioCredentials | null = null
  if (action === 'connect') {
    if (provider === 'TWILIO') {
      const accountSid = str(body.credentials?.accountSid)
      const apiKeySid = str(body.credentials?.apiKeySid)
      const secret = str(body.credentials?.secret)
      if (!TWILIO_ACCOUNT_SID.test(accountSid)) return json({ error: MSG.twilioAccount }, 400)
      if (apiKeySid && !TWILIO_API_KEY_SID.test(apiKeySid)) return json({ error: MSG.twilioKey }, 400)
      if (!TWILIO_SECRET.test(secret)) return json({ error: MSG.twilioSecret }, 400)
      twilio = { accountSid, apiKeySid: apiKeySid || null, secret }
      credential = secret
    } else {
      credential = str(provider === 'STRIPE' ? body.credentials?.secretKey : body.credentials?.publicToken)
      if (provider === 'STRIPE' && !STRIPE_KEY.test(credential)) return json({ error: MSG.stripeKey }, 400)
      if (provider === 'MAPBOX' && MAPBOX_SECRET_TOKEN.test(credential)) return json({ error: MSG.mapboxSecret }, 400)
      if (provider === 'MAPBOX' && !MAPBOX_PUBLIC_TOKEN.test(credential)) return json({ error: MSG.mapboxToken }, 400)
    }
  }

  const env = (k: string) => Deno.env.get(k)
  const oauth = isOAuthProvider(provider) ? oauthClient(provider, env) : null
  let returnOrigin = ''
  if (action === 'oauth_start') {
    const p = provider as OAuthProviderCode
    if (!oauth) return json({ error: MSG.notSetUp(p) }, 503)
    returnOrigin = typeof body.returnOrigin === 'string' ? body.returnOrigin.trim().replace(/\/+$/, '') : ''
    if (!allowedOrigins(env).includes(returnOrigin)) return json({ error: MSG.origin(p) }, 400)
  }

  // ── The caller, on their own token ──
  const url = env('SUPABASE_URL')!
  const caller = createClient(url, env('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: auth } } })
  const identity = await caller.auth.getUser()
  const user = identity.data.user
  if (!user) return json({ error: MSG.session }, 401)
  if (mustChangePassword(user, auth)) return json({ error: PASSWORD_CHANGE_REQUIRED }, 403)

  const allowed = await caller.schema(SCHEMA).rpc('fn_has_interface_privilege_in_org', {
    p_organization_id: organizationId,
    p_interface_codes: [INTERFACE],
    p_privilege_code: action === 'disconnect' ? 'DELETE' : 'UPDATE',
  })
  // Any error, and any answer but a literal true, is "no".
  if (allowed.error || allowed.data !== true) return json({ error: MSG.forbidden }, 403)

  // ── Only now: the service role, for the functions only it may call ──
  const admin = createClient(url, env('SUPABASE_SERVICE_ROLE_KEY')!).schema(SCHEMA)

  if (action === 'oauth_start') {
    const state = randomToken()
    const verifier = randomToken()
    const begun = await admin.rpc('fn_integration_oauth_begin', {
      p_state_hash: await sha256Hex(state),
      p_organization_id: organizationId,
      p_provider_code: provider,
      p_auth_user_id: user.id,
      p_code_verifier: verifier,
      p_return_origin: returnOrigin,
    })
    if (begun.error) return failure('oauth_begin', begun.error)
    return json({ authorizeUrl: oauthAuthorizeUrl(oauth!, state, await pkceChallenge(verifier)) })
  }

  if (action === 'connect') {
    let check: CheckResult
    try {
      check = provider === 'STRIPE' ? await checkStripe(credential!)
        : provider === 'TWILIO' ? await checkTwilio(twilio!)
          : await checkMapbox(credential!)
    } catch (e) {
      if (e instanceof ProviderUnavailable) return failure('provider_unreachable', e, 502, MSG.unreachable(provider))
      throw e
    }
    // A refused credential is reported and NOT stored.
    if (!check.ok) return json({ error: check.message }, 422)
    const stored = await admin.rpc('fn_integration_store', {
      p_organization_id: organizationId,
      p_provider_code: provider,
      p_config: check.config,
      p_secret: provider === 'MAPBOX' ? null : credential,   // Mapbox's public token lives in config
      p_secret_hint: hintOf(credential!),
      p_connected_by: user.id,
      p_check_ok: true,
      p_check_message: check.message,
    })
    if (stored.error) return failure('store', stored.error)
    return json({ provider, status: 'CONNECTED', message: check.message })
  }

  if (action === 'test') {
    let check: CheckResult
    try {
      if (provider === 'MAPBOX') {
        const row = await admin.from('organization_integration').select('config')
          .eq('organization_id', organizationId).eq('provider_code', provider).maybeSingle()
        if (row.error) return failure('read_config', row.error)
        const token = (row.data as { config?: { public_token?: unknown } } | null)?.config?.public_token
        if (typeof token !== 'string') return json({ error: MSG.notConnected }, 404)
        check = await checkMapbox(token)
      } else {
        const secret = await admin.rpc('fn_integration_secret', { p_organization_id: organizationId, p_provider_code: provider })
        if (secret.error) return failure('read_secret', secret.error)
        if (typeof secret.data !== 'string' || !secret.data) return json({ error: MSG.notConnected }, 404)
        if (isOAuthProvider(provider)) {
          if (!oauth) return json({ error: MSG.notSetUp(provider) }, 503)
          check = await checkOAuth(oauth, secret.data)
        } else if (provider === 'TWILIO') {
          const row = await admin.from('organization_integration').select('config')
            .eq('organization_id', organizationId).eq('provider_code', provider).maybeSingle()
          if (row.error) return failure('read_config', row.error)
          const config = (row.data as { config?: { account_sid?: unknown; api_key_sid?: unknown } } | null)?.config
          if (typeof config?.account_sid !== 'string') return json({ error: MSG.notConnected }, 404)
          check = await checkTwilio({
            accountSid: config.account_sid,
            apiKeySid: typeof config.api_key_sid === 'string' ? config.api_key_sid : null,
            secret: secret.data,
          })
        } else {
          check = await checkStripe(secret.data)
        }
      }
    } catch (e) {
      if (e instanceof ProviderUnavailable) return failure('provider_unreachable', e, 502, MSG.unreachable(provider))
      throw e
    }
    if (check.rotatedSecret) {
      const rotated = await admin.rpc('fn_integration_rotate_secret', {
        p_organization_id: organizationId, p_provider_code: provider, p_secret: check.rotatedSecret,
      })
      // The previous token is still valid; a failed write only shortens the connection's life.
      if (rotated.error) failure('rotate_secret', rotated.error)
    }
    // Facts read back on a successful check refresh the stored ones; a refusal changes no config.
    const recorded = await admin.rpc('fn_integration_record_check', {
      p_organization_id: organizationId,
      p_provider_code: provider,
      p_check_ok: check.ok,
      p_check_message: check.message,
      p_config_patch: check.ok ? check.config : {},
    })
    if (recorded.error) return failure('record_check', recorded.error)
    if (recorded.data !== true) return json({ error: MSG.notConnected }, 404)
    return json({ provider, status: check.ok ? 'CONNECTED' : 'ATTENTION', message: check.message })
  }

  // disconnect
  let revokedAtProvider: boolean | null = null
  if (provider === 'GOOGLE') {
    const secret = await admin.rpc('fn_integration_secret', { p_organization_id: organizationId, p_provider_code: provider })
    if (!secret.error && typeof secret.data === 'string' && secret.data) revokedAtProvider = await oauthRevoke(provider, secret.data)
  }
  const removed = await admin.rpc('fn_integration_remove', { p_organization_id: organizationId, p_provider_code: provider })
  if (removed.error) return failure('remove', removed.error)
  return json({
    provider,
    removed: removed.data === true,
    // Stripe and Twilio keys, Mapbox tokens and Microsoft refresh tokens cannot be revoked here:
    // the administrator does it at the provider (the page says how). Null means "not attempted".
    revokedAtProvider,
  })
})
