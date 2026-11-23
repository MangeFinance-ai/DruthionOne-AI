"""
The edge's JWT check: is this access token one that Supabase Auth issued and signed, for a
signed-in user, and still valid? Run before any route does any work.

Supabase Auth ISSUES and SIGNS the token. This service never mints one and never holds a
key that could: it only verifies, the way Supabase documents
(https://supabase.com/docs/guides/auth/jwts):

  asymmetric keys (ES256, RS256)   verified here, against the project's published public
                                   keys at /auth/v1/.well-known/jwks.json. No network call
                                   per request; the keys are cached for at most 10 minutes,
                                   as Supabase asks.
  legacy shared secret (HS256)     verified by asking Supabase Auth (GET /auth/v1/user),
                                   because the secret that signs them must never be here —
                                   it could mint a token for any user. Supabase "strongly
                                   recommends against" verifying HS256 yourself. A good
                                   answer is remembered for up to 60 seconds.
  anything else ("none", HS384…)   refused.

⚠️ THIS CHECK FAILS FAST; IT DOES NOT GRANT. Every route still sends the token on with the
   call it makes, so Supabase Auth, PostgREST and Row Level Security verify it again and
   decide what it may do. What this adds is that a forged, expired, foreign or anonymous
   token is turned away here — before a database call, an Edge Function or a model call
   is spent on it.

⚠️ NO TOKEN, CLAIM OR KEY IS EVER LOGGED. Rejections carry a reason for the audit line
   (`expired`, `bad_signature`, `wrong_issuer` …) and nothing else.
"""

import asyncio
import hashlib
import logging
import re
import time
from collections import OrderedDict
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any, Protocol

import httpx
import jwt

from ...core.config import Settings

log = logging.getLogger("backend.jwt")

# What a signed-in user's token carries (https://supabase.com/docs/guides/auth/jwt-fields).
AUDIENCE = "authenticated"
ROLE = "authenticated"
ASYMMETRIC = frozenset({"ES256", "RS256"})
LEGACY = "HS256"
REQUIRED_CLAIMS = ("exp", "iat", "sub", "aud", "iss")
LEEWAY_SECONDS = 30  # clock drift between Supabase and this service
UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", re.IGNORECASE)

# Supabase: "cached by Supabase's edge servers for 10 minutes … do not cache this data for longer."
JWKS_TTL_SECONDS = 600
# A token naming a key we have not seen triggers one refresh (a rotation may have happened),
# but no more often than this: a stream of made-up key ids must not become a stream of fetches.
JWKS_MIN_REFRESH_SECONDS = 30
# How long a legacy token Supabase Auth accepted is accepted again without asking.
LEGACY_CACHE_SECONDS = 60
LEGACY_CACHE_SIZE = 10_000


class TokenRejected(Exception):
    """
    The token was not accepted. `kind` decides what the caller is told:

      expired      the reference's "JWT expired" — refresh and try again
      invalid      not a token this service accepts, for whatever `reason`
      unavailable  could not be checked right now (Supabase Auth or its keys unreachable)
    """

    def __init__(self, kind: str, reason: str):
        super().__init__(reason)
        self.kind = kind
        self.reason = reason


@dataclass(frozen=True)
class VerifiedToken:
    user_id: str
    session_id: str | None
    expires_at: int
    method: str  # "jwks" or "auth-server"


class KeySource(Protocol):
    """Where the public keys come from. Production: `RemoteJwks`. Tests: `StaticJwks`."""

    async def key(self, kid: str, alg: str) -> Any | None: ...


def _parse_jwks(document: Any) -> dict[str, tuple[str, Any]]:
    """kid -> (alg, public key), for the signing keys of an algorithm this service accepts."""
    keys: dict[str, tuple[str, Any]] = {}
    for entry in (document or {}).get("keys") or []:
        if not isinstance(entry, dict) or not entry.get("kid"):
            continue
        if entry.get("use") not in (None, "sig"):
            continue
        alg = entry.get("alg") or {"EC": "ES256", "RSA": "RS256"}.get(entry.get("kty", ""))
        if alg not in ASYMMETRIC:
            continue
        try:
            keys[str(entry["kid"])] = (alg, jwt.PyJWK(entry, algorithm=alg).key)
        except (jwt.PyJWKError, jwt.InvalidKeyError, ValueError, TypeError):
            log.warning("jwks: skipped a key that could not be read (kid %s)", entry.get("kid"))
    return keys


class StaticJwks:
    """A fixed key set. For tests, and for a deployment that pins its keys."""

    def __init__(self, document: dict[str, Any]):
        self._keys = _parse_jwks(document)

    async def key(self, kid: str, alg: str) -> Any | None:
        found = self._keys.get(kid)
        return found[1] if found and found[0] == alg else None


class RemoteJwks:
    """
    The project's published keys, fetched and cached.

    ⚠️ A KEY IS TRUSTED ONLY IF SUPABASE PUBLISHES IT. Rotation needs nothing here: a new
       key appears in the document (Supabase publishes a standby key before using it), and
       a revoked one disappears within JWKS_TTL_SECONDS.

    ⚠️ IF SUPABASE CANNOT BE REACHED, THE LAST GOOD KEYS ARE KEPT. A refresh that fails
       leaves the previous set in place rather than refusing every user; with no set at
       all, verification is "unavailable", never "accepted".
    """

    def __init__(self, url: str, http: httpx.AsyncClient, apikey: str, clock: Callable[[], float] = time.monotonic):
        self._url = url
        self._http = http
        self._apikey = apikey
        self._clock = clock
        self._keys: dict[str, tuple[str, Any]] | None = None
        self._fetched_at = float("-inf")
        self._attempted_at = float("-inf")
        self._lock = asyncio.Lock()

    async def _refresh(self) -> None:
        self._attempted_at = self._clock()
        try:
            response = await self._http.get(self._url, headers={"apikey": self._apikey}, timeout=10.0)
            response.raise_for_status()
            keys = _parse_jwks(response.json())
        except (httpx.HTTPError, ValueError) as exc:
            log.warning("jwks: refresh failed (%s); keeping %s keys", type(exc).__name__, len(self._keys or {}))
            return
        self._keys = keys
        self._fetched_at = self._clock()

    async def key(self, kid: str, alg: str) -> Any | None:
        now = self._clock()
        wanted = self._keys is None or kid not in self._keys or now - self._fetched_at >= JWKS_TTL_SECONDS
        # ⚠️ THROTTLED IN EVERY CASE, the first fetch included: while Supabase is unreachable,
        #    or while someone sends made-up key ids, at most one fetch per interval goes out.
        if wanted and now - self._attempted_at >= JWKS_MIN_REFRESH_SECONDS:
            async with self._lock:
                # Another request may have fetched while this one waited.
                if self._clock() - self._attempted_at >= JWKS_MIN_REFRESH_SECONDS:
                    await self._refresh()
        if self._keys is None:
            raise TokenRejected("unavailable", "jwks_unreachable")
        found = self._keys.get(kid)
        return found[1] if found and found[0] == alg else None


class SupabaseJwtVerifier:
    def __init__(
        self,
        settings: Settings,
        http: httpx.AsyncClient | None,
        *,
        keys: KeySource | None = None,
        clock: Callable[[], float] = time.time,
    ):
        base = settings.supabase_url.rstrip("/")
        self._issuer = (settings.jwt_issuer or f"{base}/auth/v1").rstrip("/")
        self._user_url = f"{base}/auth/v1/user"
        self._apikey = settings.supabase_anon_key
        self._legacy_fallback = settings.jwt_legacy_fallback
        self._http = http
        self._clock = clock
        if keys is None:
            if http is None:
                raise ValueError("A remote key source needs an HTTP client.")
            keys = RemoteJwks(f"{base}/auth/v1/.well-known/jwks.json", http, settings.supabase_anon_key)
        self._keys = keys
        self._legacy_ok: OrderedDict[str, float] = OrderedDict()

    async def verify(self, token: str) -> VerifiedToken:
        try:
            header = jwt.get_unverified_header(token)
        except jwt.InvalidTokenError as exc:
            raise TokenRejected("invalid", "malformed") from exc
        alg = header.get("alg")
        if alg in ASYMMETRIC:
            return await self._verify_signed(token, alg, header.get("kid"))
        if alg == LEGACY:
            return await self._verify_legacy(token)
        raise TokenRejected("invalid", "algorithm_not_accepted")

    # ── asymmetric: verified here ────────────────────────────────────────────────────────

    async def _verify_signed(self, token: str, alg: str, kid: Any) -> VerifiedToken:
        if not isinstance(kid, str) or not kid:
            raise TokenRejected("invalid", "no_key_id")
        key = await self._keys.key(kid, alg)
        if key is None:
            raise TokenRejected("invalid", "unknown_key")
        try:
            claims = jwt.decode(
                token,
                key,
                algorithms=[alg],  # the one the key is for: never chosen by the token alone
                audience=AUDIENCE,
                issuer=self._issuer,
                leeway=LEEWAY_SECONDS,
                options={"require": list(REQUIRED_CLAIMS)},
            )
        except jwt.ExpiredSignatureError as exc:
            raise TokenRejected("expired", "expired") from exc
        except jwt.InvalidAudienceError as exc:
            raise TokenRejected("invalid", "wrong_audience") from exc
        except jwt.InvalidIssuerError as exc:
            raise TokenRejected("invalid", "wrong_issuer") from exc
        except jwt.InvalidSignatureError as exc:
            raise TokenRejected("invalid", "bad_signature") from exc
        except jwt.MissingRequiredClaimError as exc:
            raise TokenRejected("invalid", "missing_claim") from exc
        except jwt.InvalidTokenError as exc:
            raise TokenRejected("invalid", "invalid") from exc
        return self._accept(claims, "jwks")

    # ── legacy shared secret: verified by Supabase Auth ──────────────────────────────────

    async def _verify_legacy(self, token: str) -> VerifiedToken:
        if not self._legacy_fallback:
            raise TokenRejected("invalid", "legacy_not_accepted")
        # Unverified claims may only REFUSE: anything they say in favour of the token is
        # confirmed by Supabase Auth below. Refusing early spares the call for the obvious
        # cases — an expired token, another project's token, the anon or service_role key.
        try:
            claims = jwt.decode(token, options={"verify_signature": False})
        except jwt.InvalidTokenError as exc:
            raise TokenRejected("invalid", "malformed") from exc
        now = self._clock()
        exp = claims.get("exp")
        if not isinstance(exp, (int, float)):
            raise TokenRejected("invalid", "missing_claim")
        if exp + LEEWAY_SECONDS < now:
            raise TokenRejected("expired", "expired")
        if str(claims.get("iss", "")).rstrip("/") != self._issuer:
            raise TokenRejected("invalid", "wrong_issuer")
        audience = claims.get("aud")
        if AUDIENCE not in (audience if isinstance(audience, list) else [audience]):
            raise TokenRejected("invalid", "wrong_audience")
        if claims.get("role") != ROLE:
            raise TokenRejected("invalid", "wrong_role")

        digest = hashlib.sha256(token.encode()).hexdigest()  # the cache never holds the token itself
        until = self._legacy_ok.get(digest)
        if until is not None and until > now:
            self._legacy_ok.move_to_end(digest)
            return self._accept(claims, "auth-server")

        if self._http is None:
            raise TokenRejected("unavailable", "no_http_client")
        try:
            response = await self._http.get(
                self._user_url, headers={"apikey": self._apikey, "Authorization": f"Bearer {token}"}, timeout=10.0
            )
        except httpx.HTTPError as exc:
            raise TokenRejected("unavailable", "auth_server_unreachable") from exc
        if response.status_code in (401, 403):
            raise TokenRejected("invalid", "auth_server_refused")
        if response.status_code != 200:
            raise TokenRejected("unavailable", f"auth_server_{response.status_code}")

        self._legacy_ok[digest] = min(now + LEGACY_CACHE_SECONDS, float(exp))
        while len(self._legacy_ok) > LEGACY_CACHE_SIZE:
            self._legacy_ok.popitem(last=False)
        return self._accept(claims, "auth-server")

    # ── both ────────────────────────────────────────────────────────────────────────────

    def _accept(self, claims: dict[str, Any], method: str) -> VerifiedToken:
        if claims.get("role") != ROLE:
            # The anon and service_role keys are JWTs too; neither is a signed-in user.
            raise TokenRejected("invalid", "wrong_role")
        if not isinstance(claims.get("sub"), str) or not UUID.match(claims["sub"]):
            raise TokenRejected("invalid", "no_user")
        session = claims.get("session_id")
        return VerifiedToken(
            user_id=claims["sub"],
            session_id=session if isinstance(session, str) else None,
            expires_at=int(claims["exp"]),
            method=method,
        )
