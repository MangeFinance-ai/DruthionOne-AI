// Where Google or Microsoft sends the administrator back after the consent screen.
// GET ?state=…&code=… (or ?state=…&error=access_denied)
// Which provider it is comes from the STORED state (provider_code), never from this request.
//
// DEPLOY WITHOUT JWT VERIFICATION:
//   supabase functions deploy integration-oauth-callback --no-verify-jwt
// The provider's redirect carries no Supabase token. What authorizes this request instead is the
// `state`: a random value manage-integration created for a signed-in administrator who held
// UPDATE on INTEGRATIONS, stored only as a SHA-256 hash, valid for ten minutes, usable once.
//
// ⚠️ THE STATE IS TAKEN BEFORE ANYTHING ELSE, AND ONLY ONCE. fn_integration_oauth_take
//    deletes it as it reads it, so a replayed or leaked callback URL does nothing.
// ⚠️ THE BROWSER IS SENT BACK ONLY TO THE ORIGIN STORED WITH THE STATE, and only if that
//    origin is still on INTEGRATIONS_ALLOWED_ORIGINS. Nothing in this request chooses where
//    the browser goes, so this cannot be used as an open redirect.
// ⚠️ PKCE. The code is exchanged together with the verifier stored at the start; an
//    authorization code taken from this URL is useless on its own.
// ⚠️ NOTHING SECRET IS SHOWN OR LOGGED. The refresh token goes to Vault through
//    fn_integration_store; the redirect carries only a result word.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.57.4'
import {
  allowedOrigins, isOAuthProvider, oauthAccountEmail, oauthClient, oauthExchangeCode, ProviderUnavailable, scopesOf, sha256Hex,
  type OAuthProviderCode,
} from '../_shared/integrations.ts'

const NAME: Record<OAuthProviderCode, string> = { GOOGLE: 'Google', OUTLOOK: 'Microsoft' }

const page = (status: number, message: string) =>
  new Response(
    `<!doctype html><meta charset="utf-8"><title>Druthion One</title><p style="font:16px system-ui;margin:40px">${message}</p>`,
    { status, headers: { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store', 'Referrer-Policy': 'no-referrer' } },
  )

const back = (origin: string, provider: OAuthProviderCode, result: 'connected' | 'cancelled' | 'error') =>
  new Response(null, {
    status: 302,
    headers: {
      Location: `${origin}/admin/integrations?integration=${provider.toLowerCase()}&result=${result}`,
      'Cache-Control': 'no-store',
      // The callback URL carries the authorization code: never pass it on as a referrer.
      'Referrer-Policy': 'no-referrer',
    },
  })

function log(stage: string, detail: unknown) {
  console.error(JSON.stringify({ fn: 'integration-oauth-callback', stage, detail: String((detail as { message?: string })?.message ?? detail) }))
}

export const INVALID = 'This sign-in link is not valid, has expired or was already used. Start again from Administration → Integrations.'

Deno.serve(async (req) => {
  if (req.method !== 'GET') return page(405, 'Method not allowed.')
  const params = new URL(req.url).searchParams
  const state = params.get('state')
  if (!state || state.length > 200) return page(400, INVALID)

  const env = (k: string) => Deno.env.get(k)
  const admin = createClient(env('SUPABASE_URL')!, env('SUPABASE_SERVICE_ROLE_KEY')!).schema('admin')

  const taken = await admin.rpc('fn_integration_oauth_take', { p_state_hash: await sha256Hex(state) })
  if (taken.error) {
    log('take', taken.error)
    return page(500, 'Something went wrong. Nothing was saved. Start again from Administration → Integrations.')
  }
  const pending = taken.data as {
    organization_id: number; provider_code: string; auth_user_id: string; code_verifier: string; return_origin: string
  } | null
  if (!pending || !isOAuthProvider(pending.provider_code)) return page(400, INVALID)
  const provider = pending.provider_code

  // The origin was allowed when the consent began; it must still be.
  if (!allowedOrigins(env).includes(pending.return_origin)) {
    log('origin_no_longer_allowed', pending.return_origin)
    return page(400, INVALID)
  }

  if (params.get('error')) return back(pending.return_origin, provider, 'cancelled')
  const code = params.get('code')
  if (!code) return back(pending.return_origin, provider, 'error')

  const client = oauthClient(provider, env)
  if (!client) {
    log(`${provider.toLowerCase()}_not_configured`, `${provider === 'GOOGLE' ? 'GOOGLE' : 'MICROSOFT'}_OAUTH_CLIENT_ID / _SECRET missing`)
    return back(pending.return_origin, provider, 'error')
  }

  try {
    const tokens = await oauthExchangeCode(client, code, pending.code_verifier)
    if (!tokens.refreshToken) {
      log('no_refresh_token', `${NAME[provider]} returned no refresh token`)
      return back(pending.return_origin, provider, 'error')
    }
    const email = await oauthAccountEmail(client, tokens.accessToken)
    const stored = await admin.rpc('fn_integration_store', {
      p_organization_id: pending.organization_id,
      p_provider_code: provider,
      p_config: { account_email: email, scopes: [...scopesOf(provider)] },
      p_secret: tokens.refreshToken,
      p_secret_hint: null,
      p_connected_by: pending.auth_user_id,
      p_check_ok: true,
      p_check_message: email ? `Connected to the ${NAME[provider]} account ${email}.` : `Connected to ${NAME[provider]}.`,
    })
    if (stored.error) {
      log('store', stored.error)
      return back(pending.return_origin, provider, 'error')
    }
    return back(pending.return_origin, provider, 'connected')
  } catch (e) {
    log(e instanceof ProviderUnavailable ? `${provider.toLowerCase()}_unreachable` : 'unexpected', e)
    return back(pending.return_origin, provider, 'error')
  }
})
