import json
from collections.abc import Callable
from typing import Any
from urllib.parse import parse_qsl

import httpx
from pydantic import BaseModel

import time

import jwt
from cryptography.hazmat.primitives.asymmetric import ec

from app.models.llm import ModelReply
from app.core.config import Settings
from app.ai.security.auth import StaticJwks, SupabaseJwtVerifier

ORG = 7
OTHER_ORG = 8
RECEIPT_ID = "cccccccc-0000-4000-8000-00000000000c"
RECEIPT_ID_2 = "cccccccc-1111-4000-8000-00000000001c"
OTHER_ORG_RECEIPT_ID = "cccccccc-2222-4000-8000-00000000002c"
CUSTOMER_ID = "dddddddd-0000-4000-8000-00000000000d"
INVOICE_ID = "aaaaaaaa-3333-4000-8000-00000000003a"


def settings(**overrides: Any) -> Settings:
    values = {
        "SUPABASE_URL": "https://example.supabase.co",
        "SUPABASE_ANON_KEY": "anon-key",
        "AI_ALLOWED_ORIGINS": "http://localhost:5173",
    }
    values.update(overrides)
    return Settings(_env_file=None, **values)  # type: ignore[call-arg]


# ── the signed-in user's access token ────────────────────────────────────────────────────
# A real ES256 token, signed with a key made for this test run, in the shape Supabase Auth
# issues (https://supabase.com/docs/guides/auth/jwt-fields). `verifier()` trusts that key
# and no other, so every test request passes the edge's JWT check the way a real one would.

ISSUER = "https://example.supabase.co/auth/v1"
TEST_KID = "test-signing-key-1"
USER_ID = "11111111-1111-4111-8111-111111111111"
SESSION_ID = "22222222-2222-4222-8222-222222222222"
_SIGNING_KEY = ec.generate_private_key(ec.SECP256R1())


def jwks_document(kid: str = TEST_KID, key=None) -> dict[str, Any]:
    public = jwt.algorithms.ECAlgorithm.to_jwk((key or _SIGNING_KEY).public_key(), as_dict=True)
    return {"keys": [{**public, "kid": kid, "alg": "ES256", "use": "sig"}]}


def mint(*, kid: str = TEST_KID, key=None, algorithm: str = "ES256", headers: dict[str, Any] | None = None, **claims: Any) -> str:
    now = int(time.time())
    payload: dict[str, Any] = {
        "iss": ISSUER, "aud": "authenticated", "role": "authenticated", "sub": USER_ID, "session_id": SESSION_ID,
        "iat": now, "exp": now + 3600, "email": "asha@example.com", "aal": "aal1", "is_anonymous": False,
    }
    payload.update(claims)
    payload = {k: v for k, v in payload.items() if v is not None}
    signing_key = key if key is not None else _SIGNING_KEY
    # A header value of None means "leave this header out" (PyJWT refuses to encode a None kid).
    header = {k: v for k, v in {"kid": kid, **(headers or {})}.items() if v is not None}
    return jwt.encode(payload, signing_key, algorithm=algorithm, headers=header)


USER_TOKEN = mint()


def verifier(**overrides: Any) -> SupabaseJwtVerifier:
    return SupabaseJwtVerifier(settings(**overrides), http=None, keys=StaticJwks(jwks_document()))


def snapshot(*, has_access: bool = True, organization_id: int | None = ORG) -> dict[str, Any]:
    return {
        "principal": {"auth_user_id": "u-1", "profile": {"display_name": "Asha"}},
        "has_access": has_access,
        "organizations": [{"organization_id": ORG, "organization_name": "Acme Holdings"}],
        "active_context": {"active_organization_id": organization_id},
        "applications": [],
    }


def receipt_row(**overrides: Any) -> dict[str, Any]:
    row = {
        "id": RECEIPT_ID,
        "organization_id": ORG,
        "receipt_number": "RCPT-2026-00004",
        "customer_id": CUSTOMER_ID,
        "receipt_date": "2026-09-15",
        "transaction_currency_code": "USD",
        "transaction_amount": "1013.0000",
        "payment_method_code": "WIRE",
        "reference_number": "FT26091500881",
        "status_code": "POSTED",
        "status": "ACTIVE",
    }
    row.update(overrides)
    return row


def default_tables() -> dict[str, list[dict[str, Any]]]:
    return {
        "receipt": [
            receipt_row(),
            receipt_row(id=RECEIPT_ID_2, receipt_number="RCPT-2026-00009", receipt_date="2026-09-20", reference_number="OTHER-REF"),
            # Same amount, another organization: must never be read for org 7.
            receipt_row(id=OTHER_ORG_RECEIPT_ID, organization_id=OTHER_ORG, receipt_number="RCPT-OTHER-1"),
        ],
        "receipt_allocation": [
            {"id": "al-1", "receipt_id": RECEIPT_ID, "ar_invoice_id": INVOICE_ID, "allocated_txn_amount": "613.0000", "status": "ACTIVE"},
            {"id": "al-2", "receipt_id": RECEIPT_ID, "ar_invoice_id": INVOICE_ID, "allocated_txn_amount": "50.0000", "status": "REVERSED"},
        ],
        "ar_invoice": [{"id": INVOICE_ID, "invoice_number": "ARINV-2026-00003"}],
        "customer": [
            {"id": CUSTOMER_ID, "customer_name": "Red Bull Racing", "billing_email": "ap@redbull.example", "primary_contact_name": "Jane Doe"}
        ],
    }


def _matches(row: dict[str, Any], key: str, condition: str) -> bool:
    op, _, value = condition.partition(".")
    cell = row.get(key)
    if op == "eq":
        if key == "transaction_amount":
            from decimal import Decimal

            return Decimal(str(cell)) == Decimal(value)
        return str(cell) == value
    if op == "in":
        return str(cell) in value.strip("()").split(",")
    if op == "gte":
        return str(cell) >= value
    if op == "lte":
        return str(cell) <= value
    raise AssertionError(f"unexpected filter {key}={condition}")


def supabase_transport(
    *,
    tables: dict[str, list[dict[str, Any]]] | None = None,
    identity: dict[str, Any] | None = None,
    user_ok: bool = True,
    privileges: Callable[[list[str], str], Any] | None = None,
    table_status: dict[str, int] | None = None,
    seen: list[httpx.Request] | None = None,
) -> httpx.MockTransport:
    """
    A fake Supabase: Auth's /user, the two RPCs this service may call, and PostgREST table
    reads with eq/in/gte/lte filters. Anything else — any write — fails the test.
    """
    data = tables if tables is not None else default_tables()

    def handler(request: httpx.Request) -> httpx.Response:
        if seen is not None:
            seen.append(request)
        path = request.url.path
        if path == "/auth/v1/user":
            return httpx.Response(200, json={"id": "u-1"}) if user_ok else httpx.Response(401, json={"msg": "bad jwt"})
        if request.method == "POST" and path == "/rest/v1/rpc/fn_current_identity_and_access":
            return httpx.Response(200, json=identity if identity is not None else snapshot())
        if request.method == "POST" and path == "/rest/v1/rpc/fn_has_interface_privilege_in_org":
            body = json.loads(request.content)
            assert body["p_organization_id"] == ORG
            answer = privileges(body["p_interface_codes"], body["p_privilege_code"]) if privileges else True
            if isinstance(answer, int) and not isinstance(answer, bool):
                return httpx.Response(answer, json={"code": "42501"})
            return httpx.Response(200, json=answer)
        if request.method == "GET" and path.startswith("/rest/v1/"):
            table = path.rsplit("/", 1)[-1]
            if table_status and table in table_status:
                return httpx.Response(table_status[table], json={"code": "42501"})
            params = parse_qsl(request.url.query.decode())
            rows = list(data.get(table, []))
            limit = None
            for key, condition in params:
                if key in ("select", "order"):
                    continue
                if key == "limit":
                    limit = int(condition)
                    continue
                rows = [r for r in rows if _matches(r, key, condition)]
            return httpx.Response(200, json=rows[:limit] if limit else rows)
        raise AssertionError(f"unexpected request {request.method} {path}")

    return httpx.MockTransport(handler)


class FakeModel:
    """Replays a parsed output (or a refusal) and records exactly what it was sent."""

    def __init__(self, parsed: BaseModel | None = None, *, refused: bool = False):
        self.parsed = parsed
        self.refused = refused
        self.calls: list[dict[str, Any]] = []

    async def parse(self, *, system, content, output_type, effort):
        self.calls.append({"system": system, "content": content, "output_type": output_type, "effort": effort})
        return ModelReply(parsed=self.parsed, refused=self.refused, input_tokens=120, output_tokens=80)
