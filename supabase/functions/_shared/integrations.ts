// Integrations: the providers, how each credential is checked, and the OAuth providers' flows.
// Shared by manage-integration and integration-oauth-callback. NOT a Supabase function
// (the leading underscore keeps it out of `supabase functions deploy`).
//
// ⚠️ A CREDENTIAL IS ACCEPTED ONLY IF THE PROVIDER ACCEPTS IT. Every check below calls the
//    provider with the credential and reads back something harmless (the Stripe account's
//    name, the Mapbox token's owner, the Google or Microsoft account's email, the Twilio
//    account's friendly name). Nothing is stored that the provider refused.
// ⚠️ NO CREDENTIAL IS LOGGED OR RETURNED. Messages here are written for the administrator
//    and never quote the key, the token or the provider's raw response.
// ⚠️ OAUTH PROVIDERS ASK FOR IDENTITY ONLY. Google: openid, email, profile. Microsoft: openid,
//    email, profile, offline_access (needed for a refresh token) and User.Read (to read the
//    signed-in account's address). Features that need Calendar, Drive or Mail add their scope
//    when they are built, and the administrator reconnects to grant it. Asking for everything
//    up front would hand over access nothing uses yet, and those are "sensitive" scopes that
//    need the provider's app verification / admin consent.

export type ProviderCode = 'GOOGLE' | 'STRIPE' | 'MAPBOX' | 'OUTLOOK' | 'TWILIO'
export const PROVIDERS: readonly ProviderCode[] = ['GOOGLE', 'STRIPE', 'MAPBOX', 'OUTLOOK', 'TWILIO']

/** Providers connected through a consent screen rather than a pasted key. */
export type OAuthProviderCode = 'GOOGLE' | 'OUTLOOK'
export const OAUTH_PROVIDERS: readonly OAuthProviderCode[] = ['GOOGLE', 'OUTLOOK']
export const isOAuthProvider = (p: unknown): p is OAuthProviderCode => OAUTH_PROVIDERS.includes(p as OAuthProviderCode)

export interface CheckResult {
  ok: boolean
  /** One sentence for the administrator. Never contains the credential. */
  message: string
  /** Non-secret facts to keep with the connection. */
  config: Record<string, unknown>
  /**
   * A replacement for the stored secret, when the provider issued one during the check
   * (Microsoft rotates refresh tokens on every use). Never returned to a caller.
   */
  rotatedSecret?: string
}

/** The provider could not be reached or answered unexpectedly: nothing is decided, nothing is stored. */
export class ProviderUnavailable extends Error {}

/** The last four characters, for recognising a key later. Never more. */
export const hintOf = (secret: string) => `…${secret.slice(-4)}`

const TIMEOUT_MS = 10_000

async function call(url: string, init: RequestInit = {}): Promise<Response> {
  try {
    return await fetch(url, { ...init, signal: AbortSignal.timeout(TIMEOUT_MS) })
  } catch {
    throw new ProviderUnavailable(url)
  }
}

async function jsonOf(res: Response): Promise<Record<string, unknown>> {
  try {
    const body = await res.json()
    return body && typeof body === 'object' ? (body as Record<string, unknown>) : {}
  } catch {
    return {}
  }
}

// ── Stripe ────────────────────────────────────────────────────────────────────────────

/** A secret (sk_) or restricted (rk_) key, test or live. Publishable keys (pk_) are refused: they cannot act on the account. */
export const STRIPE_KEY = /^(sk|rk)_(test|live)_[A-Za-z0-9]{16,}$/

export async function checkStripe(key: string): Promise<CheckResult> {
  const livemode = key.includes('_live_')
  const keyType = key.startsWith('rk_') ? 'restricted' : 'secret'
  const res = await call('https://api.stripe.com/v1/account', { headers: { Authorization: `Bearer ${key}` } })
  if (res.status === 401) return { ok: false, message: 'Stripe rejected this key. Check that it was copied in full and has not been rolled.', config: {} }
  if (res.status === 403) {
    // A restricted key without "Read account" permission: the key is real, it just cannot read this.
    return {
      ok: true,
      message: 'Stripe accepted this key. It cannot read account details, which is expected for a restricted key.',
      config: { livemode, key_type: keyType },
    }
  }
  if (res.status !== 200) throw new ProviderUnavailable(`stripe ${res.status}`)
  const account = await jsonOf(res)
  const profile = (account.business_profile ?? {}) as { name?: unknown }
  const dashboard = ((account.settings as { dashboard?: { display_name?: unknown } } | undefined)?.dashboard ?? {})
  const name = [profile.name, dashboard.display_name, account.email].find((v) => typeof v === 'string' && v.trim()) as string | undefined
  return {
    ok: true,
    message: name ? `Connected to the Stripe account ${name}${livemode ? '' : ' (test mode)'}.` : `Connected to Stripe${livemode ? '' : ' (test mode)'}.`,
    config: { account_id: typeof account.id === 'string' ? account.id : null, account_name: name ?? null, livemode, key_type: keyType },
  }
}

// ── Mapbox ────────────────────────────────────────────────────────────────────────────

/** A PUBLIC token. It is made for browsers and will be used there for maps. */
export const MAPBOX_PUBLIC_TOKEN = /^pk\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/
/** A secret token: refused, because what is stored here will be handed to browsers. */
export const MAPBOX_SECRET_TOKEN = /^sk\./

export async function checkMapbox(token: string): Promise<CheckResult> {
  const res = await call(`https://api.mapbox.com/tokens/v2?access_token=${encodeURIComponent(token)}`)
  const body = await jsonOf(res)
  const code = typeof body.code === 'string' ? body.code : ''
  if (res.status === 200 && code === 'TokenValid') {
    const info = (body.token ?? {}) as { user?: unknown; usage?: unknown }
    if (info.usage && info.usage !== 'pk') {
      return { ok: false, message: 'This is not a public token. Use a token that starts with pk.', config: {} }
    }
    return {
      ok: true,
      message: typeof info.user === 'string' ? `Valid public token for the Mapbox account ${info.user}.` : 'Valid Mapbox public token.',
      config: { public_token: token, account: typeof info.user === 'string' ? info.user : null },
    }
  }
  if (code.startsWith('Token') || res.status === 401 || res.status === 403) {
    const why = code === 'TokenExpired' ? 'it has expired' : code === 'TokenRevoked' ? 'it was revoked' : 'it is not valid'
    return { ok: false, message: `Mapbox did not accept this token: ${why}.`, config: {} }
  }
  throw new ProviderUnavailable(`mapbox ${res.status}`)
}

// ── Twilio ────────────────────────────────────────────────────────────────────────────

/** The account to act on. Not a secret: it appears in every Twilio API URL. */
export const TWILIO_ACCOUNT_SID = /^AC[0-9a-fA-F]{32}$/
/** Optional API key (preferred: it can be revoked without touching the account's Auth Token). */
export const TWILIO_API_KEY_SID = /^SK[0-9a-fA-F]{32}$/
/** The Auth Token (32 hex) or the API key's secret (32 alphanumerics). */
export const TWILIO_SECRET = /^[A-Za-z0-9]{32}$/

export interface TwilioCredentials {
  accountSid: string
  /** When present, `secret` is this API key's secret; otherwise it is the account's Auth Token. */
  apiKeySid: string | null
  secret: string
}

export async function checkTwilio(c: TwilioCredentials): Promise<CheckResult> {
  const user = c.apiKeySid ?? c.accountSid
  const res = await call(`https://api.twilio.com/2010-04-01/Accounts/${encodeURIComponent(c.accountSid)}.json`, {
    headers: { Authorization: `Basic ${btoa(`${user}:${c.secret}`)}` },
  })
  if (res.status === 401) {
    return {
      ok: false,
      message: c.apiKeySid
        ? 'Twilio rejected this API key. Check the key SID and secret, and that the key has not been deleted.'
        : 'Twilio rejected this Auth Token. Check that it was copied in full and has not been rotated.',
      config: {},
    }
  }
  if (res.status === 403 || res.status === 404) {
    return { ok: false, message: 'Twilio accepted the credentials but not for this Account SID. Check that the key belongs to this account.', config: {} }
  }
  if (res.status !== 200) throw new ProviderUnavailable(`twilio ${res.status}`)
  const account = await jsonOf(res)
  const name = typeof account.friendly_name === 'string' && account.friendly_name.trim() ? account.friendly_name.trim() : null
  const status = typeof account.status === 'string' ? account.status : null
  const type = typeof account.type === 'string' ? account.type : null
  const config = {
    account_sid: c.accountSid,
    api_key_sid: c.apiKeySid,
    account_name: name,
    account_status: status,
    account_type: type,
    credential_type: c.apiKeySid ? 'api_key' : 'auth_token',
  }
  if (status && status !== 'active') {
    return { ok: false, message: `The Twilio account${name ? ` ${name}` : ''} is ${status}. Reactivate it in the Twilio Console.`, config }
  }
  return {
    ok: true,
    message: `Connected to the Twilio account ${name ?? c.accountSid}${type === 'Trial' ? ' (trial)' : ''}.`,
    config,
  }
}

// ── OAuth 2.0 with PKCE: Google and Microsoft (Outlook) ────────────────────────────────

export const GOOGLE_SCOPES = ['openid', 'email', 'profile'] as const
export const MICROSOFT_SCOPES = ['openid', 'email', 'profile', 'offline_access', 'User.Read'] as const

const GOOGLE_AUTHORIZE = 'https://accounts.google.com/o/oauth2/v2/auth'
const GOOGLE_TOKEN = 'https://oauth2.googleapis.com/token'
const GOOGLE_USERINFO = 'https://openidconnect.googleapis.com/v1/userinfo'
const GOOGLE_REVOKE = 'https://oauth2.googleapis.com/revoke'
const MICROSOFT_LOGIN = 'https://login.microsoftonline.com'
const MICROSOFT_ME = 'https://graph.microsoft.com/v1.0/me?$select=mail,userPrincipalName'

/** The address an OAuth consent screen must be on. The browser refuses to follow anything else. */
export const OAUTH_CONSENT_ORIGIN: Record<OAuthProviderCode, string> = {
  GOOGLE: 'https://accounts.google.com',
  OUTLOOK: MICROSOFT_LOGIN,
}

export interface OAuthClient {
  provider: OAuthProviderCode
  clientId: string
  clientSecret: string
  redirectUri: string
  /** Microsoft only: which accounts may sign in. 'common' (default), 'organizations', 'consumers' or a tenant id. */
  tenant?: string
}
/** Kept for the Google-only call sites and tests. */
export type GoogleClient = OAuthClient

const callbackUri = (supabaseUrl: string) => `${supabaseUrl.replace(/\/+$/, '')}/functions/v1/integration-oauth-callback`

/** A Microsoft tenant segment: one of the well-known names, a GUID, or a verified domain. Anything else falls back to 'common'. */
const TENANT = /^(common|organizations|consumers|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[a-z0-9-]+(\.[a-z0-9-]+)+)$/i

/** The platform's OAuth client for a provider, or null when this deployment has none configured. */
export function oauthClient(provider: OAuthProviderCode, env: (key: string) => string | undefined): OAuthClient | null {
  const supabaseUrl = env('SUPABASE_URL')
  if (!supabaseUrl) return null
  if (provider === 'GOOGLE') {
    const clientId = env('GOOGLE_OAUTH_CLIENT_ID')
    const clientSecret = env('GOOGLE_OAUTH_CLIENT_SECRET')
    if (!clientId || !clientSecret) return null
    return { provider, clientId, clientSecret, redirectUri: callbackUri(supabaseUrl) }
  }
  const clientId = env('MICROSOFT_OAUTH_CLIENT_ID')
  const clientSecret = env('MICROSOFT_OAUTH_CLIENT_SECRET')
  if (!clientId || !clientSecret) return null
  const tenant = env('MICROSOFT_OAUTH_TENANT')?.trim()
  return { provider, clientId, clientSecret, redirectUri: callbackUri(supabaseUrl), tenant: tenant && TENANT.test(tenant) ? tenant : 'common' }
}

/** The platform's Google OAuth client, or null when this deployment has none configured. */
export const googleClient = (env: (key: string) => string | undefined) => oauthClient('GOOGLE', env)

const base64url = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')

export const randomToken = () => base64url(crypto.getRandomValues(new Uint8Array(32)))

export async function sha256Hex(text: string): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text)))
  return [...digest].map((b) => b.toString(16).padStart(2, '0')).join('')
}

export async function pkceChallenge(verifier: string): Promise<string> {
  return base64url(new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(verifier))))
}

const microsoftEndpoint = (client: OAuthClient, path: 'authorize' | 'token') =>
  `${MICROSOFT_LOGIN}/${encodeURIComponent(client.tenant ?? 'common')}/oauth2/v2.0/${path}`

export const scopesOf = (provider: OAuthProviderCode): readonly string[] => (provider === 'GOOGLE' ? GOOGLE_SCOPES : MICROSOFT_SCOPES)

export function oauthAuthorizeUrl(client: OAuthClient, state: string, codeChallenge: string): string {
  const common = {
    client_id: client.clientId,
    redirect_uri: client.redirectUri,
    response_type: 'code',
    scope: scopesOf(client.provider).join(' '),
    state,
    code_challenge: codeChallenge,
    code_challenge_method: 'S256',
  }
  if (client.provider === 'GOOGLE') {
    const params = new URLSearchParams({
      ...common,
      // A refresh token is what makes this a lasting connection; Google issues one only with offline access and a fresh consent.
      access_type: 'offline',
      prompt: 'consent',
      include_granted_scopes: 'true',
    })
    return `${GOOGLE_AUTHORIZE}?${params}`
  }
  // Microsoft issues a refresh token whenever offline_access is granted; select_account lets the
  // administrator pick the organization's mailbox rather than whichever account is signed in.
  const params = new URLSearchParams({ ...common, response_mode: 'query', prompt: 'select_account' })
  return `${microsoftEndpoint(client, 'authorize')}?${params}`
}

export const googleAuthorizeUrl = oauthAuthorizeUrl

const tokenUrl = (client: OAuthClient) => (client.provider === 'GOOGLE' ? GOOGLE_TOKEN : microsoftEndpoint(client, 'token'))

export async function oauthExchangeCode(client: OAuthClient, code: string, codeVerifier: string): Promise<{ accessToken: string; refreshToken: string | null }> {
  const form: Record<string, string> = {
    grant_type: 'authorization_code', code, code_verifier: codeVerifier,
    client_id: client.clientId, client_secret: client.clientSecret, redirect_uri: client.redirectUri,
  }
  if (client.provider === 'OUTLOOK') form.scope = MICROSOFT_SCOPES.join(' ')
  const res = await call(tokenUrl(client), {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams(form),
  })
  if (res.status !== 200) throw new ProviderUnavailable(`${client.provider.toLowerCase()} token ${res.status}`)
  const body = await jsonOf(res)
  if (typeof body.access_token !== 'string') throw new ProviderUnavailable(`${client.provider.toLowerCase()} token: no access token`)
  return { accessToken: body.access_token, refreshToken: typeof body.refresh_token === 'string' ? body.refresh_token : null }
}

export const googleExchangeCode = oauthExchangeCode

/** The signed-in account's address, for showing which account is connected. Null if it cannot be read. */
export async function oauthAccountEmail(client: OAuthClient, accessToken: string): Promise<string | null> {
  const res = await call(client.provider === 'GOOGLE' ? GOOGLE_USERINFO : MICROSOFT_ME, { headers: { Authorization: `Bearer ${accessToken}` } })
  if (res.status !== 200) return null
  const body = await jsonOf(res)
  const email = client.provider === 'GOOGLE' ? body.email : (body.mail ?? body.userPrincipalName)
  return typeof email === 'string' && email ? email : null
}

export async function googleAccountEmail(accessToken: string): Promise<string | null> {
  return oauthAccountEmail({ provider: 'GOOGLE', clientId: '', clientSecret: '', redirectUri: '' }, accessToken)
}

const NAME: Record<OAuthProviderCode, string> = { GOOGLE: 'Google', OUTLOOK: 'Microsoft' }

/**
 * Is the stored refresh token still good? Both providers answer invalid_grant once it is revoked
 * or expired. Microsoft answers with a NEW refresh token: it is returned as `rotatedSecret` so the
 * caller stores it (otherwise the connection dies 90 days after it was made).
 */
export async function checkOAuth(client: OAuthClient, refreshToken: string): Promise<CheckResult> {
  const form: Record<string, string> = { grant_type: 'refresh_token', refresh_token: refreshToken, client_id: client.clientId, client_secret: client.clientSecret }
  if (client.provider === 'OUTLOOK') form.scope = MICROSOFT_SCOPES.join(' ')
  const res = await call(tokenUrl(client), {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams(form),
  })
  if (res.status === 200) {
    const body = await jsonOf(res)
    const rotated = typeof body.refresh_token === 'string' && body.refresh_token !== refreshToken ? body.refresh_token : undefined
    return { ok: true, message: `${NAME[client.provider]} accepted the connection.`, config: {}, ...(rotated ? { rotatedSecret: rotated } : {}) }
  }
  const body = await jsonOf(res)
  if (res.status === 400 && body.error === 'invalid_grant') {
    return { ok: false, message: `${NAME[client.provider]} no longer accepts this connection: it was revoked or has expired. Reconnect.`, config: {} }
  }
  throw new ProviderUnavailable(`${client.provider.toLowerCase()} refresh ${res.status}`)
}

export const checkGoogle = checkOAuth

/** Best effort: tell Google to forget the token. A failure here never blocks a disconnect. */
export async function googleRevoke(token: string): Promise<boolean> {
  try {
    const res = await call(GOOGLE_REVOKE, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ token }),
    })
    return res.status === 200
  } catch {
    return false
  }
}

/**
 * Revoke at the provider, where the provider offers it. Google does; Microsoft has no endpoint
 * that revokes one app's refresh token (revokeSignInSessions signs the PERSON out of every app
 * and must never be called here), so Outlook answers null and the page tells the administrator
 * to remove the app at https://myapps.microsoft.com.
 */
export async function oauthRevoke(provider: OAuthProviderCode, token: string): Promise<boolean | null> {
  return provider === 'GOOGLE' ? googleRevoke(token) : null
}

/** The app origins a consent screen may return to. Exact matches only; never taken from the request alone. */
export function allowedOrigins(env: (key: string) => string | undefined): string[] {
  return (env('INTEGRATIONS_ALLOWED_ORIGINS') ?? '')
    .split(',')
    .map((o) => o.trim().replace(/\/+$/, ''))
    .filter((o) => /^https?:\/\/[^/?#]+$/.test(o))
}
