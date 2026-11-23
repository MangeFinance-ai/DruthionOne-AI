"""
The edge's JWT check (app/ai/security/auth.py): which tokens get through, which are
refused and why, how the project's public keys are fetched and cached, and how a legacy
(HS256) token is checked with Supabase Auth. Then the same check seen from the routes: a
refused token costs no database, Edge Function or model call.
"""

import base64
import json
import logging
from typing import Any

import httpx
import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import ec, rsa

from app.ai.security.auth import (
    JWKS_MIN_REFRESH_SECONDS,
    JWKS_TTL_SECONDS,
    LEGACY_CACHE_SECONDS,
    RemoteJwks,
    StaticJwks,
    SupabaseJwtVerifier,
    TokenRejected,
)
from app.main import create_app
from tests.fakes import (
    ISSUER,
    SESSION_ID,
    TEST_KID,
    USER_ID,
    FakeModel,
    mint,
    settings,
    supabase_transport,
    jwks_document,
    verifier,
)

JWKS_URL = "https://example.supabase.co/auth/v1/.well-known/jwks.json"
USER_URL = "https://example.supabase.co/auth/v1/user"
LEGACY_SECRET = "legacy-jwt-secret-that-this-service-never-holds"


async def rejected(token: str, v: SupabaseJwtVerifier | None = None) -> TokenRejected:
    with pytest.raises(TokenRejected) as caught:
        await (v or verifier()).verify(token)
    return caught.value


def legacy(**claims: Any) -> str:
    """A token signed the old way, with the project's shared secret — as Supabase Auth would."""
    return mint(algorithm="HS256", key=LEGACY_SECRET, headers={"kid": None}, **claims)


class Clock:
    def __init__(self, now: float = 1_000_000.0):
        self.now = now

    def __call__(self) -> float:
        return self.now


# ── what gets through ────────────────────────────────────────────────────────────────────


async def test_a_token_signed_by_the_projects_key_for_a_signed_in_user_is_accepted() -> None:
    verified = await verifier().verify(mint())
    assert (verified.user_id, verified.session_id, verified.method) == (USER_ID, SESSION_ID, "jwks")


async def test_an_rs256_key_is_accepted_too() -> None:
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    public = jwt.algorithms.RSAAlgorithm.to_jwk(key.public_key(), as_dict=True)
    v = SupabaseJwtVerifier(settings(), http=None, keys=StaticJwks({"keys": [{**public, "kid": "rsa-1", "alg": "RS256"}]}))
    assert (await v.verify(mint(kid="rsa-1", key=key, algorithm="RS256"))).user_id == USER_ID


async def test_an_audience_given_as_a_list_is_accepted() -> None:
    assert (await verifier().verify(mint(aud=["authenticated", "other"]))).user_id == USER_ID


async def test_a_token_a_few_seconds_past_expiry_is_still_accepted_for_clock_drift() -> None:
    import time

    assert await verifier().verify(mint(exp=int(time.time()) - 10))


# ── what is refused, and why ─────────────────────────────────────────────────────────────


async def test_an_expired_token_is_expired() -> None:
    import time

    exc = await rejected(mint(exp=int(time.time()) - 120))
    assert (exc.kind, exc.reason) == ("expired", "expired")


@pytest.mark.parametrize(
    ("token", "reason"),
    [
        (lambda: mint(iss="https://another-project.supabase.co/auth/v1"), "wrong_issuer"),
        (lambda: mint(aud="anon"), "wrong_audience"),
        (lambda: mint(role="anon"), "wrong_role"),  # an anonymous sign-in
        (lambda: mint(role="service_role"), "wrong_role"),
        (lambda: mint(sub="not-a-user-id"), "no_user"),
        (lambda: mint(sub=None), "missing_claim"),
        (lambda: mint(exp=None), "missing_claim"),
        (lambda: mint(kid="a-key-nobody-published"), "unknown_key"),
        (lambda: mint(key=ec.generate_private_key(ec.SECP256R1())), "bad_signature"),  # right kid, wrong key
        (lambda: mint(headers={"kid": None}), "no_key_id"),
        (lambda: "not-a-jwt", "malformed"),
        (lambda: "a.b.c", "malformed"),
        (lambda: "", "malformed"),
    ],
)
async def test_a_token_that_is_not_a_signed_in_users_is_invalid(token, reason: str) -> None:
    exc = await rejected(token())
    assert (exc.kind, exc.reason) == ("invalid", reason)


async def test_a_token_whose_payload_was_edited_after_signing_is_refused() -> None:
    header, payload, signature = mint().split(".")
    claims = json.loads(base64.urlsafe_b64decode(payload + "=="))
    claims["sub"] = "33333333-3333-4333-8333-333333333333"  # someone else
    forged = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    exc = await rejected(f"{header}.{forged}.{signature}")
    assert exc.reason == "bad_signature"


@pytest.mark.parametrize("alg", ["none", "HS384", "HS512", "PS256", "ES384", "EdDSA"])
async def test_an_algorithm_this_service_does_not_accept_is_refused_before_any_key_is_used(alg: str) -> None:
    header = base64.urlsafe_b64encode(json.dumps({"alg": alg, "typ": "JWT", "kid": TEST_KID}).encode()).decode().rstrip("=")
    payload = mint().split(".")[1]
    exc = await rejected(f"{header}.{payload}.")
    assert exc.reason == "algorithm_not_accepted"


async def test_the_public_key_used_as_an_hmac_secret_is_refused() -> None:
    """
    The classic confusion attack: sign HS256 using the PUBLISHED public key as the secret,
    hoping the verifier uses the key it has with whatever algorithm the token names. PyJWT
    refuses to make such a token, so it is built by hand here.
    """
    import hashlib
    import hmac
    import time

    def b64(data: bytes) -> str:
        return base64.urlsafe_b64encode(data).decode().rstrip("=")

    published = json.dumps(jwks_document()["keys"][0]).encode()
    now = int(time.time())
    header = b64(json.dumps({"alg": "HS256", "typ": "JWT", "kid": TEST_KID}).encode())
    payload = b64(json.dumps({"iss": ISSUER, "aud": "authenticated", "role": "authenticated", "sub": USER_ID, "iat": now, "exp": now + 600}).encode())
    signature = b64(hmac.new(published, f"{header}.{payload}".encode(), hashlib.sha256).digest())
    forged = f"{header}.{payload}.{signature}"

    # Legacy tokens off: refused outright.
    assert (await rejected(forged, verifier(EDGE_JWT_LEGACY_FALLBACK="false"))).reason == "legacy_not_accepted"
    # Legacy tokens on: never checked against the published key — only Supabase Auth can accept it, and it does not.
    server = AuthServer(401)
    assert (await rejected(forged, legacy_verifier(server))).reason == "auth_server_refused"
    assert len(server.calls) == 1


# ── the project's published keys ─────────────────────────────────────────────────────────


class Jwks:
    """A stand-in for the key-discovery endpoint that counts its fetches."""

    def __init__(self, document: dict[str, Any] | None = None, *, status: int = 200):
        self.document = document if document is not None else jwks_document()
        self.status = status
        self.fetches = 0
        self.requests: list[httpx.Request] = []

    def client(self) -> httpx.AsyncClient:
        def handler(request: httpx.Request) -> httpx.Response:
            assert str(request.url) == JWKS_URL, request.url
            self.fetches += 1
            self.requests.append(request)
            if isinstance(self.status, Exception):
                raise self.status
            return httpx.Response(self.status, json=self.document)

        return httpx.AsyncClient(transport=httpx.MockTransport(handler))


def remote(source: Jwks, clock: Clock) -> SupabaseJwtVerifier:
    keys = RemoteJwks(JWKS_URL, source.client(), "anon-key", clock=clock)
    return SupabaseJwtVerifier(settings(), http=None, keys=keys)


async def test_keys_are_fetched_once_and_reused_within_ten_minutes() -> None:
    source, clock = Jwks(), Clock()
    v = remote(source, clock)
    for _ in range(5):
        await v.verify(mint())
    clock.now += JWKS_TTL_SECONDS - 1
    await v.verify(mint())
    assert source.fetches == 1
    assert source.requests[0].headers["apikey"] == "anon-key"


async def test_keys_are_fetched_again_after_ten_minutes_and_a_withdrawn_key_stops_working() -> None:
    source, clock = Jwks(), Clock()
    v = remote(source, clock)
    await v.verify(mint())
    source.document = {"keys": []}  # the key was revoked
    clock.now += JWKS_TTL_SECONDS
    exc = await rejected(mint(), v)
    assert source.fetches == 2 and exc.reason == "unknown_key"


async def test_a_rotated_in_key_is_picked_up_at_once_but_made_up_key_ids_cannot_force_a_fetch_storm() -> None:
    source, clock = Jwks(), Clock()
    v = remote(source, clock)
    await v.verify(mint())
    clock.now += JWKS_MIN_REFRESH_SECONDS

    new_key = ec.generate_private_key(ec.SECP256R1())
    source.document = {"keys": jwks_document()["keys"] + jwks_document("rotated-key", new_key)["keys"]}
    assert (await v.verify(mint(kid="rotated-key", key=new_key))).user_id == USER_ID  # one refresh, then accepted
    assert source.fetches == 2

    for i in range(50):
        await rejected(mint(kid=f"made-up-{i}"), v)
    assert source.fetches == 2  # within the refresh interval: no more fetches


async def test_with_no_keys_and_supabase_unreachable_every_token_is_unavailable_never_accepted() -> None:
    source, clock = Jwks(status=httpx.ConnectError("down")), Clock()
    v = remote(source, clock)
    for _ in range(10):
        exc = await rejected(mint(), v)
        assert (exc.kind, exc.reason) == ("unavailable", "jwks_unreachable")
    assert source.fetches == 1  # and the failing fetch is throttled too


async def test_a_failed_refresh_keeps_the_last_good_keys() -> None:
    source, clock = Jwks(), Clock()
    v = remote(source, clock)
    await v.verify(mint())
    source.status = 503
    clock.now += JWKS_TTL_SECONDS
    assert (await v.verify(mint())).user_id == USER_ID
    assert source.fetches == 2


async def test_only_signing_keys_of_an_accepted_algorithm_are_trusted() -> None:
    usable = jwks_document()["keys"][0]
    document = {
        "keys": [
            {**usable, "kid": "enc-key", "use": "enc"},
            {**usable, "kid": "es384-key", "alg": "ES384"},
            {"kty": "oct", "kid": "secret-key", "alg": "HS256", "k": "c2VjcmV0"},  # a shared secret must never be trusted from here
            {"kid": "broken", "kty": "EC", "alg": "ES256", "crv": "P-256", "x": "AA", "y": "AA"},
            usable,
        ]
    }
    v = SupabaseJwtVerifier(settings(), http=None, keys=StaticJwks(document))
    assert await v.verify(mint())
    for kid in ("enc-key", "es384-key", "secret-key", "broken"):
        assert (await rejected(mint(kid=kid), v)).reason == "unknown_key"


async def test_a_token_cannot_choose_a_different_algorithm_for_a_published_key() -> None:
    """The key is ES256: a token naming RS256 with that key id is refused, not tried."""
    rsa_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    exc = await rejected(mint(algorithm="RS256", key=rsa_key))
    assert exc.reason == "unknown_key"


# ── legacy tokens (HS256): checked with Supabase Auth ────────────────────────────────────


class AuthServer:
    def __init__(self, status: int | Exception = 200):
        self.status = status
        self.calls: list[httpx.Request] = []

    def client(self) -> httpx.AsyncClient:
        def handler(request: httpx.Request) -> httpx.Response:
            assert str(request.url) == USER_URL
            self.calls.append(request)
            if isinstance(self.status, Exception):
                raise self.status
            return httpx.Response(self.status, json={"id": USER_ID})

        return httpx.AsyncClient(transport=httpx.MockTransport(handler))


def legacy_verifier(server: AuthServer, clock: Clock | None = None, **overrides: Any) -> SupabaseJwtVerifier:
    import time

    return SupabaseJwtVerifier(settings(**overrides), http=server.client(), keys=StaticJwks(jwks_document()), clock=clock or time.time)


async def test_a_legacy_token_is_accepted_when_supabase_auth_accepts_it_and_remembered_briefly() -> None:
    server = AuthServer()
    v = legacy_verifier(server)
    token = legacy()
    verified = await v.verify(token)
    assert (verified.user_id, verified.method) == (USER_ID, "auth-server")
    await v.verify(token)
    await v.verify(token)
    assert len(server.calls) == 1  # remembered
    assert server.calls[0].headers["authorization"] == f"Bearer {token}"
    assert server.calls[0].headers["apikey"] == "anon-key"


async def test_a_remembered_legacy_token_is_asked_about_again_after_a_minute() -> None:
    import time

    server, clock = AuthServer(), Clock(time.time())
    v = legacy_verifier(server, clock)
    token = legacy()
    await v.verify(token)
    clock.now += LEGACY_CACHE_SECONDS
    server.status = 401  # signed out in the meantime
    assert (await rejected(token, v)).reason == "auth_server_refused"
    assert len(server.calls) == 2


@pytest.mark.parametrize(
    ("claims", "kind", "reason"),
    [
        ({"exp": 1}, "expired", "expired"),
        ({"iss": "https://another-project.supabase.co/auth/v1"}, "invalid", "wrong_issuer"),
        ({"role": "anon", "sub": None}, "invalid", "wrong_role"),  # the legacy anon key
        ({"role": "service_role", "sub": None}, "invalid", "wrong_role"),  # the legacy service_role key
        ({"aud": "anon"}, "invalid", "wrong_audience"),
    ],
)
async def test_an_obviously_wrong_legacy_token_is_refused_without_asking_supabase(claims: dict[str, Any], kind: str, reason: str) -> None:
    server = AuthServer()
    exc = await rejected(legacy(**claims), legacy_verifier(server))
    assert (exc.kind, exc.reason) == (kind, reason)
    assert server.calls == []


async def test_a_legacy_token_supabase_refuses_is_invalid_even_though_its_claims_look_right() -> None:
    server = AuthServer(401)
    v = legacy_verifier(server)
    assert (await rejected(legacy(), v)).reason == "auth_server_refused"
    assert (await rejected(legacy(), v)).reason == "auth_server_refused"
    assert len(server.calls) == 2  # a refusal is never remembered as an acceptance


@pytest.mark.parametrize("status", [httpx.ConnectError("down"), 500, 502])
async def test_when_supabase_auth_cannot_answer_a_legacy_token_is_unavailable(status) -> None:
    exc = await rejected(legacy(), legacy_verifier(AuthServer(status)))
    assert exc.kind == "unavailable"


async def test_legacy_tokens_can_be_switched_off() -> None:
    server = AuthServer()
    exc = await rejected(legacy(), legacy_verifier(server, EDGE_JWT_LEGACY_FALLBACK="false"))
    assert exc.reason == "legacy_not_accepted" and server.calls == []


async def test_the_legacy_cache_never_holds_a_token() -> None:
    server = AuthServer()
    v = legacy_verifier(server)
    token = legacy()
    await v.verify(token)
    assert token not in repr(v._legacy_ok) and all(len(k) == 64 for k in v._legacy_ok)


def test_the_service_holds_no_secret_that_could_sign_a_token() -> None:
    from app.core.config import Settings

    names = " ".join(Settings.model_fields) + " " + " ".join(str(f.alias) for f in Settings.model_fields.values())
    for word in ("jwt_secret", "JWT_SECRET", "signing_key", "SIGNING_KEY", "private", "PRIVATE"):
        assert word not in names, word


# ── seen from the routes ─────────────────────────────────────────────────────────────────


def expired_token() -> str:
    import time

    return mint(exp=int(time.time()) - 600)


async def call(method: str, path: str, *, token: str, headers: dict[str, str] | None = None, json_body: Any = None):
    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        if request.url.path.startswith(("/rest/v1/rpc/fn_set", "/functions/v1/")):
            return httpx.Response(200, json={"changed": True})
        return supabase_transport().handle_request(request)

    asgi = create_app(settings(), model=FakeModel(), http=httpx.AsyncClient(transport=httpx.MockTransport(handler)), jwt_verifier=verifier())
    async with asgi.router.lifespan_context(asgi):
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
            response = await client.request(
                method, path, json=json_body, headers={"Authorization": f"Bearer {token}", **(headers or {})}
            )
            return response, seen


RPC = ("POST", "/rest/v1/rpc/fn_set_organization_status", {"apikey": "anon-key", "Content-Profile": "admin"}, {"p_organization_id": 1042, "p_status": False})
FUNCTION = ("POST", "/functions/v1/delete-organization", {"apikey": "anon-key"}, {"organizationId": 1042, "confirmation": "ACME-01", "reason": "x"})


async def test_an_expired_token_gets_the_references_jwt_expired_and_no_call_is_made() -> None:
    method, path, headers, body = RPC
    response, seen = await call(method, path, token=expired_token(), headers=headers, json_body=body)
    assert response.status_code == 401 and response.json()["message"] == "JWT expired" and response.json()["code"] == "JWT_EXPIRED"
    assert seen == []

    method, path, headers, body = FUNCTION
    response, seen = await call(method, path, token=expired_token(), headers=headers, json_body=body)
    assert response.status_code == 401 and response.json() == {"error": "JWT expired"}
    assert seen == []


async def test_a_forged_token_is_invalid_jwt_and_says_nothing_about_why() -> None:
    method, path, headers, body = RPC
    forged = mint(key=ec.generate_private_key(ec.SECP256R1()))
    response, seen = await call(method, path, token=forged, headers=headers, json_body=body)
    assert response.status_code == 401 and response.json()["message"] == "Invalid JWT"
    assert "signature" not in response.text
    assert seen == []


async def test_when_the_token_cannot_be_checked_the_answer_is_503_not_401() -> None:
    method, path, headers, body = RPC
    seen: list[httpx.Request] = []

    def down(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        raise httpx.ConnectError("down")

    http = httpx.AsyncClient(transport=httpx.MockTransport(down))
    asgi = create_app(settings(), model=FakeModel(), http=http)  # the real verifier: it must fetch keys
    async with asgi.router.lifespan_context(asgi):
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
            response = await client.post(path, json=body, headers={"Authorization": f"Bearer {mint()}", **headers})
    assert response.status_code == 503 and response.json()["code"] == "AUTH_UNAVAILABLE"
    assert [r.url.path for r in seen] == ["/auth/v1/.well-known/jwks.json"]  # only the key fetch, never the call itself


async def test_the_production_verifier_fetches_the_projects_keys_and_lets_a_good_token_through() -> None:
    seen: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request.url.path)
        if request.url.path == "/auth/v1/.well-known/jwks.json":
            return httpx.Response(200, json=jwks_document())
        return httpx.Response(200, json={"changed": True})

    asgi = create_app(settings(), model=FakeModel(), http=httpx.AsyncClient(transport=httpx.MockTransport(handler)))
    method, path, headers, body = RPC
    async with asgi.router.lifespan_context(asgi):
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
            for _ in range(3):
                response = await client.post(path, json=body, headers={"Authorization": f"Bearer {mint()}", **headers})
                assert response.status_code == 200
    assert seen == ["/auth/v1/.well-known/jwks.json"] + [path] * 3  # keys once, then one call per request


@pytest.mark.parametrize("token", ["expired", "forged", "anonymous"])
async def test_an_ai_route_refuses_a_bad_token_before_any_database_or_model_call(token: str) -> None:
    import time

    bad = {
        "expired": mint(exp=int(time.time()) - 600),
        "forged": mint(key=ec.generate_private_key(ec.SECP256R1())),
        "anonymous": mint(role="anon"),
    }[token]
    model = FakeModel()
    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return supabase_transport().handle_request(request)

    asgi = create_app(settings(), model=model, http=httpx.AsyncClient(transport=httpx.MockTransport(handler)), jwt_verifier=verifier())
    async with asgi.router.lifespan_context(asgi):
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
            listed = await client.get("/ai/agents", headers={"Authorization": f"Bearer {bad}"})
            run = await client.post(
                "/ai/agents/receipt_message/run",
                json={"context": {"screenCode": "MFIN_MI_RECEIPT", "recordRef": "cccccccc-0000-4000-8000-00000000000c"}},
                headers={"Authorization": f"Bearer {bad}"},
            )
    for response in (listed, run):
        assert response.status_code == 401 and response.json()["error"]["hint"] == "ROOT-1001"
    assert seen == [] and model.calls == []


async def test_the_token_route_needs_no_token_and_is_not_checked(caplog: pytest.LogCaptureFixture) -> None:
    sent: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        sent.append(request)
        return httpx.Response(200, json={"access_token": "issued-by-supabase"})

    asgi = create_app(settings(), model=FakeModel(), http=httpx.AsyncClient(transport=httpx.MockTransport(handler)), jwt_verifier=verifier())
    async with asgi.router.lifespan_context(asgi):
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
            response = await client.post(
                "/auth/v1/token?grant_type=password", json={"email": "a@example.com", "password": "pw"}, headers={"apikey": "anon-key"}
            )
    # Supabase Auth issues and signs the token; this service only relays the sign-in.
    assert response.status_code == 200 and response.json() == {"access_token": "issued-by-supabase"}
    assert [r.url.path for r in sent] == ["/auth/v1/token"]


async def test_no_token_or_claim_reaches_the_logs(caplog: pytest.LogCaptureFixture) -> None:
    caplog.set_level(logging.DEBUG)
    for name in ("backend.api", "backend.jwt", "ai_service.audit"):
        logging.getLogger(name).addHandler(caplog.handler)
    try:
        forged = mint(key=ec.generate_private_key(ec.SECP256R1()))
        method, path, headers, body = RPC
        await call(method, path, token=forged, headers=headers, json_body=body)
        await call("GET", "/ai/agents", token=forged)
        await call(method, path, token=mint(), headers=headers, json_body=body)
    finally:
        for name in ("backend.api", "backend.jwt", "ai_service.audit"):
            logging.getLogger(name).removeHandler(caplog.handler)
    logged = "\n".join(r.getMessage() for r in caplog.records)
    for secret in (forged, mint().split(".")[1][:20], USER_ID, "asha@example.com", ISSUER):
        assert secret not in logged
