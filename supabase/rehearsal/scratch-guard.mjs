/* global Buffer */
// The wrong-project guard for every rehearsal SCRIPT (the SQL side has its own: the zz_rehearsal_marker schema).
//
// A rehearsal script uses the SERVICE-ROLE key, which can change or delete anything in the project it belongs to. So the one
// mistake this file makes impossible is running such a script against DruthionOne (live) or SSN. It refuses -- before any
// network call -- unless ALL of these hold:
//
//   1. REHEARSAL_APPROVED is exactly "yes-scratch-only"   (a person typed it for this run; there is no default)
//   2. REHEARSAL_SCRATCH_REF names a project that is NOT live and NOT SSN
//   3. SUPABASE_URL is exactly https://<that ref>.supabase.co
//   4. the service-role key's own `ref` claim is that same project (a live key with a scratch URL is refused)
//      -- a non-JWT key (sb_secret_...) carries no ref, so it is refused unless REHEARSAL_KEY_UNVERIFIED=yes is also set.
//
// Live and SSN are hard-coded on purpose: the list of projects that must never be touched does not come from the environment.
export const NEVER_TOUCH = Object.freeze({
  ftvphmlllttgtpmmgzvp: 'DruthionOne (live)',
  jyfzglsougbnqvpansps: 'SSN',
})

const decodeClaims = (jwt) => {
  const parts = String(jwt ?? '').split('.')
  if (parts.length !== 3) return null
  try {
    return JSON.parse(Buffer.from(parts[1].replace(/-/g, '+').replace(/_/g, '/'), 'base64').toString('utf8'))
  } catch {
    return null
  }
}

/** Throws an Error whose message says exactly which guard refused. Returns { ref, url } when every guard passes. */
export function assertScratchTarget(env) {
  const ref = env.REHEARSAL_SCRATCH_REF
  const url = env.SUPABASE_URL
  const key = env.SUPABASE_SERVICE_ROLE_KEY

  if (env.REHEARSAL_APPROVED !== 'yes-scratch-only') {
    throw new Error('REFUSING: REHEARSAL_APPROVED is not "yes-scratch-only". This script runs only with an explicit, per-run approval.')
  }
  if (!ref || !/^[a-z]{20}$/.test(ref)) {
    throw new Error('REFUSING: REHEARSAL_SCRATCH_REF must be the 20-letter project ref of the SCRATCH project.')
  }
  for (const [never, name] of Object.entries(NEVER_TOUCH)) {
    if (ref === never || String(url ?? '').includes(never)) {
      throw new Error(`REFUSING: that is ${name}. This script must never run against it.`)
    }
  }
  if (url !== `https://${ref}.supabase.co`) {
    throw new Error(`REFUSING: SUPABASE_URL must be exactly https://${ref}.supabase.co (the scratch project), got "${url ?? ''}".`)
  }
  if (!key) throw new Error('REFUSING: SUPABASE_SERVICE_ROLE_KEY is not set.')

  const claims = decodeClaims(key)
  if (claims) {
    if (claims.ref !== ref) throw new Error(`REFUSING: the service-role key belongs to project "${claims.ref ?? '(unknown)'}", not the scratch project "${ref}".`)
    if (claims.role !== 'service_role') throw new Error(`REFUSING: the key's role is "${claims.role}", expected service_role.`)
  } else if (env.REHEARSAL_KEY_UNVERIFIED !== 'yes') {
    throw new Error('REFUSING: the key is not a JWT, so its project cannot be verified. Set REHEARSAL_KEY_UNVERIFIED=yes only if you have confirmed it is the SCRATCH project\'s secret key.')
  }
  return { ref, url }
}
