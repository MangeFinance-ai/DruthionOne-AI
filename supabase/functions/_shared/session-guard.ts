// The forced-password-change guard, at the EDGE FUNCTION boundary.
//
// A session whose account still holds a TEMPORARY password (auth.users.raw_app_meta_data.must_change_password = true) may do exactly three things:
// change that password (change-own-password), refresh its session, and sign out. Every other function that acts on behalf of a signed-in caller
// refuses it -- BEFORE any service-role client exists -- so this is independent of, and in addition to, the database's own guard
// (migration 280000: the pre-request hook, the restrictive row-level-security policy and the RBAC engine).
//
// ⚠️ TWO SERVER-CONTROLLED VIEWS ARE CHECKED: the user the Auth server returns (so a token minted before an administrator SET the flag is
//    denied immediately), and the already-verified JWT's app_metadata claim (so an old token minted WHILE flagged stays denied after the
//    password change until refresh). user_metadata is editable by the user and is never read.
// ⚠️ change-own-password must NOT use this: it is the one function that requires the flag to be set.
// ⚠️ A CLIENT-SIDE guard alone is not a boundary: the route guard in the browser (AuthContext status 'password-change') only decides what is DRAWN.

export const PASSWORD_CHANGE_REQUIRED = 'You must change your temporary password before using this service.'

function tokenRequiresPasswordChange(authorization: string | null | undefined): boolean {
  if (!authorization) return false
  const token = authorization.match(/^Bearer\s+(.+)$/i)?.[1]
  const payload = token?.split('.')[1]
  if (!payload) return true
  try {
    const padded = payload.replace(/-/g, '+').replace(/_/g, '/').padEnd(Math.ceil(payload.length / 4) * 4, '=')
    const claims = JSON.parse(atob(padded)) as { app_metadata?: { must_change_password?: unknown } }
    return claims.app_metadata?.must_change_password === true
  } catch {
    // `auth.getUser()` has already authenticated the request before callers use this helper. A token that cannot also be inspected here is
    // an impossible/unknown security state, so fail closed instead of letting a stale temporary-password token reach a service-role client.
    return true
  }
}

/**
 * Both views of the flag matter:
 * - the Auth-server user blocks a token minted before an administrator SET the flag;
 * - the verified JWT claim blocks a token minted while flagged even after the account flag is cleared, until refresh.
 */
export const mustChangePassword = (
  user: { app_metadata?: unknown } | null | undefined,
  authorization?: string | null,
): boolean =>
  (user?.app_metadata as { must_change_password?: unknown } | undefined)?.must_change_password === true
  || tokenRequiresPasswordChange(authorization)
