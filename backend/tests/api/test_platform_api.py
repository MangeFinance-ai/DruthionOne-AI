"""
The documented API (app/api/) against the API reference, as data
(app/core/documented_endpoints.json).

Every documented endpoint has a route with the documented method, path and headers; every
route validates its request; and every route then makes exactly ONE call — to the database
function, table, Edge Function or Supabase Auth endpoint the reference documents, with the
caller's own token — and passes the answer back unchanged.

Supabase is a mock here: these tests prove what this service sends and returns, not what
the database does with it.
"""

import json
import logging
from functools import lru_cache
from typing import Any

import httpx
import pytest

from app.core.documented import MANIFEST_PATH, manifest
from app.main import create_app
from tests.fakes import FakeModel, settings, USER_TOKEN, verifier

ENDPOINTS = sorted(manifest().values(), key=lambda e: e["id"])
DOCUMENTED_PREFIXES = ("/auth/v1/", "/rest/v1/", "/functions/v1/")
ANON_KEY = "anon-key"  # what tests/fakes.settings() configures as SUPABASE_ANON_KEY
UPSTREAM = "https://example.supabase.co"
TOKEN = USER_TOKEN


class Upstream:
    """A stand-in for Supabase: records every request and answers with whatever `reply` says."""

    def __init__(self, reply=None):
        self.seen: list[httpx.Request] = []
        self.reply = reply

    def transport(self) -> httpx.MockTransport:
        def handler(request: httpx.Request) -> httpx.Response:
            self.seen.append(request)
            if self.reply is not None:
                return self.reply(request)
            return httpx.Response(200, json={"ok": True})

        return httpx.MockTransport(handler)


def app_with(upstream: Upstream, **overrides: Any):
    return create_app(settings(**overrides), model=FakeModel(), http=httpx.AsyncClient(transport=upstream.transport()), jwt_verifier=verifier())


@lru_cache
def openapi() -> dict[str, Any]:
    return app_with(Upstream()).openapi()


def headers_for(endpoint: dict[str, Any], *, apikey: str | None = ANON_KEY, token: bool = True, profile: bool = True) -> dict[str, str]:
    headers: dict[str, str] = {}
    if apikey:
        headers["apikey"] = apikey
    if token and endpoint["needs_access_token"]:
        headers["Authorization"] = f"Bearer {TOKEN}"
    if profile and endpoint["profile_header"]:
        headers[endpoint["profile_header"]] = endpoint["profile"]
    return headers


async def send(
    endpoint: dict[str, Any],
    *,
    upstream: Upstream | None = None,
    headers: dict[str, str] | None = None,
    body: Any = ...,
    query: Any = None,
) -> tuple[httpx.Response, Upstream]:
    upstream = upstream or Upstream()
    asgi = app_with(upstream)
    async with asgi.router.lifespan_context(asgi):
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
            example = endpoint["example"]
            payload = example["body"] if body is ... else body
            response = await client.request(
                endpoint["method"],
                endpoint["path"],
                params=example["query"] if query is None else query,
                json=payload if endpoint["method"] != "GET" and payload is not None else None,
                headers=headers_for(endpoint) if headers is None else headers,
            )
            return response, upstream


def is_function(endpoint: dict[str, Any]) -> bool:
    return endpoint["path"].startswith("/functions/v1/")


def is_table(endpoint: dict[str, Any]) -> bool:
    return endpoint["path"].startswith("/rest/v1/") and "/rpc/" not in endpoint["path"]


def sample_reply(endpoint: dict[str, Any]):
    """Answers the way the reference says this endpoint answers."""

    def reply(_: httpx.Request) -> httpx.Response:
        if endpoint["success_status"] == 204 or "sample" not in endpoint:
            return httpx.Response(endpoint["success_status"])
        return httpx.Response(endpoint["success_status"], json=endpoint["sample"])

    return reply


# ── the reference and the routes agree ───────────────────────────────────────────────────


def test_the_manifest_is_the_whole_reference() -> None:
    assert len(ENDPOINTS) == 62
    by_method: dict[str, int] = {}
    for endpoint in ENDPOINTS:
        by_method[endpoint["method"]] = by_method.get(endpoint["method"], 0) + 1
    assert by_method == {"GET": 5, "POST": 53, "PATCH": 3, "DELETE": 1}  # the reference's own count
    assert len({e["group"] for e in ENDPOINTS}) == 10
    assert MANIFEST_PATH.name == "documented_endpoints.json"
    assert json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))[0]["id"] == "authentication/sign-in"  # the reference's order


def test_every_documented_endpoint_has_a_route_and_there_is_no_undocumented_one() -> None:
    paths = openapi()["paths"]
    routed = {(method.upper(), path) for path, operations in paths.items() if path.startswith(DOCUMENTED_PREFIXES) for method in operations}
    documented_routes = {(e["method"], e["path"]) for e in ENDPOINTS}
    assert routed == documented_routes
    # 62 endpoints, 61 routes: sign-in and refresh are both POST /auth/v1/token, told apart by grant_type.
    assert len(documented_routes) == 61


def test_every_route_is_labelled_with_its_group_title_and_a_unique_operation_id() -> None:
    paths = openapi()["paths"]
    titles = {(e["method"], e["path"]): e["group_title"] for e in ENDPOINTS}
    seen: set[str] = set()
    for path, operations in paths.items():
        for method, operation in operations.items():
            assert operation["operationId"] not in seen, operation["operationId"]
            seen.add(operation["operationId"])
            assert operation.get("summary"), path
            if path.startswith(DOCUMENTED_PREFIXES):
                assert operation["tags"] == [titles[(method.upper(), path)]]
                assert "501" not in operation["responses"]  # nothing is a stub any more


def test_the_ai_routes_are_served_beside_the_documented_api() -> None:
    paths = openapi()["paths"]
    assert {p for p in paths if p.startswith("/ai/")} == {
        "/ai/agents",
        "/ai/agents/{agent_id}/run",
        "/ai/chat",
        "/ai/chat/{conversation_id}/decision",
        "/ai/import/ap-bill/extract",
        "/ai/reports/propose",
    }


# ── every route: one call, to the documented thing, as the caller ────────────────────────


@pytest.mark.parametrize("endpoint", ENDPOINTS, ids=lambda e: e["id"])
async def test_the_documented_request_becomes_one_call_to_what_the_reference_documents(endpoint: dict[str, Any]) -> None:
    response, upstream = await send(endpoint, upstream=Upstream(sample_reply(endpoint)))

    (call,) = upstream.seen  # exactly one, never two
    assert call.method == endpoint["method"]
    assert str(call.url).split("?")[0] == UPSTREAM + endpoint["path"]  # the configured project, the documented path
    assert dict(call.url.params) == endpoint["example"]["query"]

    # This service's own public key, the caller's own token, the documented product area.
    assert call.headers["apikey"] == ANON_KEY
    if endpoint["needs_access_token"]:
        assert call.headers["authorization"] == f"Bearer {TOKEN}"
    else:
        assert "authorization" not in call.headers
    for header in ("content-profile", "accept-profile"):
        expected = endpoint["profile"] if endpoint["profile_header"] and endpoint["profile_header"].lower() == header else None
        assert call.headers.get(header) == expected

    # The body is the documented body: nothing added, nothing dropped, nothing retyped.
    example = endpoint["example"]["body"]
    if endpoint["method"] == "GET" or example is None:
        assert call.content in (b"", b"{}")
    else:
        assert json.loads(call.content) == example

    # …and the answer comes back as it was given.
    assert response.status_code == endpoint["success_status"]
    if endpoint["success_status"] == 204 or "sample" not in endpoint:
        assert response.content == b""
    else:
        assert response.json() == endpoint["sample"]


@pytest.mark.parametrize("endpoint", ENDPOINTS, ids=lambda e: e["id"])
async def test_a_refusal_from_the_database_or_function_is_passed_back_unchanged(endpoint: dict[str, Any]) -> None:
    refusal = {"error": "Only an administrator may do this."} if is_function(endpoint) else {
        "code": "P0001", "details": None, "hint": None, "message": "You do not have permission to do this in this organization.",
    }
    response, upstream = await send(endpoint, upstream=Upstream(lambda _: httpx.Response(403, json=refusal)))
    assert response.status_code == 403 and response.json() == refusal
    assert len(upstream.seen) == 1  # no retry on a refusal


def test_the_only_key_ever_sent_on_is_the_configured_public_key() -> None:
    # Structural, not sampled: forward() reads the key from settings and from nowhere else.
    import inspect

    from app.core import upstream

    source = inspect.getsource(upstream.forward)
    assert 'headers = {"apikey": settings.supabase_anon_key}' in source
    assert 'request.headers.get("apikey")' not in source and "request.headers['apikey']" not in source


# ── the headers the reference requires: refused here, before any call ────────────────────


@pytest.mark.parametrize("endpoint", ENDPOINTS, ids=lambda e: e["id"])
async def test_a_request_without_the_api_key_or_with_another_key_makes_no_call(endpoint: dict[str, Any]) -> None:
    response, upstream = await send(endpoint, headers=headers_for(endpoint, apikey=None))
    assert response.status_code == 401
    message = response.json()["error"] if is_function(endpoint) else response.json()["message"]
    assert message == "No API key found in request"  # the reference's own wording

    # Any other key — a service-role key included — is refused, so it can never be sent on.
    response, other = await send(endpoint, headers=headers_for(endpoint, apikey="service-role-key"))
    assert response.status_code == 401
    assert (response.json()["error"] if is_function(endpoint) else response.json()["message"]) == "Invalid API key"
    assert upstream.seen == [] and other.seen == []


@pytest.mark.parametrize("endpoint", [e for e in ENDPOINTS if e["needs_access_token"]], ids=lambda e: e["id"])
async def test_a_request_without_an_access_token_makes_no_call(endpoint: dict[str, Any]) -> None:
    for authorization in (None, "Bearer ", "Basic abc"):
        headers = headers_for(endpoint, token=False)
        if authorization:
            headers["Authorization"] = authorization
        response, upstream = await send(endpoint, headers=headers)
        assert response.status_code == 401 and upstream.seen == []
        if not is_function(endpoint):
            assert response.json()["code"] == "NOT_SIGNED_IN"


def test_only_the_two_token_endpoints_take_no_access_token() -> None:
    assert sorted(e["id"] for e in ENDPOINTS if not e["needs_access_token"]) == ["authentication/refresh-token", "authentication/sign-in"]


@pytest.mark.parametrize("endpoint", [e for e in ENDPOINTS if e["profile_header"]], ids=lambda e: e["id"])
async def test_a_missing_or_wrong_profile_header_makes_no_call(endpoint: dict[str, Any]) -> None:
    expected = 404 if "/rpc/" in endpoint["path"] else 406
    wrong = "wfo" if endpoint["profile"] != "wfo" else "mfin"
    for value in (None, wrong):
        headers = headers_for(endpoint, profile=False)
        if value:
            headers[endpoint["profile_header"]] = value
        response, upstream = await send(endpoint, headers=headers)
        assert response.status_code == expected and upstream.seen == []
        assert response.json()["code"] == "PROFILE_HEADER" and endpoint["profile"] in response.json()["hint"]


def test_the_profile_header_follows_the_method_as_the_reference_says() -> None:
    for endpoint in ENDPOINTS:
        if endpoint["path"].startswith("/rest/v1/"):
            assert endpoint["profile_header"] == ("Accept-Profile" if endpoint["method"] == "GET" else "Content-Profile"), endpoint["id"]
            assert endpoint["profile"] in ("admin", "wfo", "mfin")
        else:
            assert endpoint["profile_header"] is None, endpoint["id"]


# ── request validation: refused here, before any call ────────────────────────────────────


def required_body_parameters(endpoint: dict[str, Any]) -> list[str]:
    operation = openapi()["paths"][endpoint["path"]][endpoint["method"].lower()]
    schema = operation.get("requestBody", {}).get("content", {}).get("application/json", {}).get("schema", {})
    if "$ref" in schema:
        schema = openapi()["components"]["schemas"][schema["$ref"].rsplit("/", 1)[1]]
    return list(schema.get("required", []))


WITH_REQUIRED_BODY = [e for e in ENDPOINTS if e["method"] != "GET" and isinstance(e["example"]["body"], dict) and required_body_parameters(e)]
RPCS_WITH_PARAMETERS = [e for e in ENDPOINTS if "/rpc/" in e["path"] and isinstance(e["example"]["body"], dict) and e["example"]["body"]]
TABLE_ROUTES_WITH_A_FILTER = [e for e in ENDPOINTS if is_table(e) and e["example"]["query"]]
TABLE_WRITES_WITH_A_FILTER = [e for e in TABLE_ROUTES_WITH_A_FILTER if e["method"] in ("PATCH", "DELETE")]
TABLE_READS = [e for e in ENDPOINTS if is_table(e) and e["method"] == "GET"]


def filter_name(endpoint: dict[str, Any]) -> str:
    return next(name for name, value in endpoint["example"]["query"].items() if value.startswith("eq."))


def test_the_groups_used_below_are_not_empty() -> None:
    assert len(WITH_REQUIRED_BODY) >= 35 and len(RPCS_WITH_PARAMETERS) >= 35
    assert (len(TABLE_ROUTES_WITH_A_FILTER), len(TABLE_WRITES_WITH_A_FILTER), len(TABLE_READS)) == (8, 4, 4)


@pytest.mark.parametrize("endpoint", WITH_REQUIRED_BODY, ids=lambda e: e["id"])
async def test_a_body_missing_a_required_parameter_is_a_400_that_names_it_and_makes_no_call(endpoint: dict[str, Any]) -> None:
    missing = required_body_parameters(endpoint)[0]
    body = {k: v for k, v in endpoint["example"]["body"].items() if k != missing}
    response, upstream = await send(endpoint, body=body)
    assert response.status_code == 400 and upstream.seen == [], response.text
    if is_function(endpoint):
        assert response.json() == {"error": "The request was not accepted. Check the parameter names and values."}
    else:
        assert response.json()["code"] == "INVALID_REQUEST" and missing in response.json()["details"]


@pytest.mark.parametrize("endpoint", RPCS_WITH_PARAMETERS, ids=lambda e: e["id"])
async def test_an_rpc_refuses_a_parameter_the_reference_does_not_document(endpoint: dict[str, Any]) -> None:
    response, upstream = await send(endpoint, body={**endpoint["example"]["body"], "p_not_a_parameter": 1})
    assert response.status_code == 400 and "p_not_a_parameter" in response.json()["details"]
    assert upstream.seen == []


@pytest.mark.parametrize("endpoint", TABLE_ROUTES_WITH_A_FILTER, ids=lambda e: e["id"])
async def test_a_table_route_requires_its_documented_filter_and_only_as_eq_one_id(endpoint: dict[str, Any]) -> None:
    name = filter_name(endpoint)
    for query in ({}, {name: "neq.0"}, {name: "eq.1,or=(id.neq.0)"}, {name: "in.(1,2,3)"}, {name: "1042"}):
        response, upstream = await send(endpoint, query=query)
        assert response.status_code == 400 and response.json()["code"] == "INVALID_REQUEST", query
        assert upstream.seen == [], query


@pytest.mark.parametrize("endpoint", TABLE_WRITES_WITH_A_FILTER, ids=lambda e: e["id"])
async def test_a_change_or_removal_passes_on_only_the_documented_filter(endpoint: dict[str, Any]) -> None:
    name = filter_name(endpoint)
    query = {**endpoint["example"]["query"], "or": "(status.eq.ACTIVE,status.eq.INACTIVE)", "columns": "status", "on_conflict": "id", "limit": "500"}
    _, upstream = await send(endpoint, query=query)
    (call,) = upstream.seen
    assert dict(call.url.params) == {name: endpoint["example"]["query"][name]}


@pytest.mark.parametrize("endpoint", TABLE_READS, ids=lambda e: e["id"])
async def test_a_read_passes_on_the_reference_filters_order_and_paging(endpoint: dict[str, Any]) -> None:
    query = {**endpoint["example"]["query"], "status": "eq.ACTIVE", "order": "id.asc", "limit": "25", "offset": "50"}
    _, upstream = await send(endpoint, query=query)
    (call,) = upstream.seen
    assert dict(call.url.params) == query
    assert call.method == "GET" and call.content == b""


@pytest.mark.parametrize("endpoint", [e for e in ENDPOINTS if is_table(e) and e["method"] in ("POST", "PATCH")], ids=lambda e: e["id"])
async def test_prefer_is_passed_on_only_to_ask_for_the_saved_record(endpoint: dict[str, Any]) -> None:
    for prefer, sent in (("return=representation", "return=representation"), ("return=minimal", "return=minimal"), (None, None)):
        headers = headers_for(endpoint)
        if prefer:
            headers["Prefer"] = prefer
        _, upstream = await send(endpoint, headers=headers)
        assert upstream.seen[0].headers.get("prefer") == sent
    # "create or overwrite" and anything else is refused before a call is made.
    for prefer in ("resolution=merge-duplicates", "return=representation, resolution=merge-duplicates", "tx=rollback", "count=exact", ""):
        response, upstream = await send(endpoint, headers={**headers_for(endpoint), "Prefer": prefer})
        assert response.status_code == 400 and upstream.seen == [], prefer


async def test_prefer_is_never_passed_on_to_a_function_or_an_rpc() -> None:
    for endpoint_id in ("organizations/set-organization-status", "organizations/delete-organization-permanently", "organizations/delete-organization"):
        endpoint = manifest()[endpoint_id]
        _, upstream = await send(endpoint, headers={**headers_for(endpoint), "Prefer": "resolution=merge-duplicates"})
        assert "prefer" not in upstream.seen[0].headers


# ── the token route ──────────────────────────────────────────────────────────────────────


async def test_the_token_route_checks_the_body_fits_the_grant_and_sends_only_that_grants_fields() -> None:
    sign_in, refresh = manifest()["authentication/sign-in"], manifest()["authentication/refresh-token"]
    for query, body in (
        ({"grant_type": "password"}, {"email": "a@example.com"}),
        ({"grant_type": "refresh_token"}, {"email": "a@example.com", "password": "x"}),
        ({"grant_type": "magic"}, sign_in["example"]["body"]),
        ({}, sign_in["example"]["body"]),
    ):
        response, upstream = await send(sign_in, query=query, body=body)
        assert response.status_code == 400 and upstream.seen == []

    # A password grant never carries a refresh token on, and the reverse.
    _, upstream = await send(sign_in, body={"email": "a@example.com", "password": "pw", "refresh_token": "stale"})
    assert json.loads(upstream.seen[0].content) == {"email": "a@example.com", "password": "pw"}
    assert dict(upstream.seen[0].url.params) == {"grant_type": "password"}
    _, upstream = await send(refresh, body={"refresh_token": "r-1", "email": "a@example.com", "password": "pw"})
    assert json.loads(upstream.seen[0].content) == {"refresh_token": "r-1"}
    assert dict(upstream.seen[0].url.params) == {"grant_type": "refresh_token"}


# ── what is sent on, in detail ───────────────────────────────────────────────────────────


async def test_a_parameter_left_out_is_left_out_and_one_sent_as_null_stays_null() -> None:
    endpoint = manifest()["organizations/set-organization-status"]
    _, upstream = await send(endpoint, body={"p_organization_id": 1042, "p_status": False})
    assert json.loads(upstream.seen[0].content) == {"p_organization_id": 1042, "p_status": False}  # no p_reason: the function's default applies
    _, upstream = await send(endpoint, body={"p_organization_id": 1042, "p_status": False, "p_reason": None})
    assert json.loads(upstream.seen[0].content) == {"p_organization_id": 1042, "p_status": False, "p_reason": None}


async def test_amounts_sent_as_text_arrive_as_the_same_text() -> None:
    endpoint = manifest()["billing/create-customer-invoice"]
    body = json.loads(json.dumps(endpoint["example"]["body"]))
    body["p_lines"][0].update(quantity="10.5000", unitPrice="0.10", taxAmount="0")
    _, upstream = await send(endpoint, body=body)
    line = json.loads(upstream.seen[0].content)["p_lines"][0]
    assert (line["quantity"], line["unitPrice"], line["taxAmount"]) == ("10.5000", "0.10", "0")  # never a float


async def test_a_field_the_reference_example_does_not_show_still_reaches_a_nested_object_and_a_table() -> None:
    invoice = manifest()["billing/create-customer-invoice"]
    body = json.loads(json.dumps(invoice["example"]["body"]))
    body["p_header"]["transactionCurrencyCode"] = "INR"
    _, upstream = await send(invoice, body=body)
    assert json.loads(upstream.seen[0].content)["p_header"]["transactionCurrencyCode"] == "INR"

    customer = manifest()["customers/update-customer"]
    _, upstream = await send(customer, body={"primary_contact_name": "Jordan Lee"})
    assert json.loads(upstream.seen[0].content) == {"primary_contact_name": "Jordan Lee"}


async def test_no_part_of_the_address_comes_from_the_request() -> None:
    endpoint = manifest()["organizations/set-organization-status"]
    headers = {**headers_for(endpoint), "Host": "evil.example", "X-Forwarded-Host": "evil.example", "X-Supabase-Url": "https://evil.example"}
    _, upstream = await send(endpoint, headers=headers)
    assert str(upstream.seen[0].url) == UPSTREAM + "/rest/v1/rpc/fn_set_organization_status"
    assert upstream.seen[0].headers["host"] == "example.supabase.co"


# ── when no answer comes back ────────────────────────────────────────────────────────────


@pytest.mark.parametrize(("failure", "status", "code"), [(httpx.ConnectError("refused"), 502, "UPSTREAM_UNAVAILABLE"), (httpx.ReadTimeout("slow"), 504, "UPSTREAM_TIMEOUT")])
async def test_no_answer_is_said_plainly_and_never_as_nothing_was_changed(failure: Exception, status: int, code: str) -> None:
    def reply(_: httpx.Request) -> httpx.Response:
        raise failure

    rpc, function = manifest()["billing/create-customer-invoice"], manifest()["organizations/create-organization"]
    response, upstream = await send(rpc, upstream=Upstream(reply))
    assert response.status_code == status and response.json()["code"] == code
    assert "check whether it took effect" in response.json()["message"] and len(upstream.seen) == 1  # and no retry of a write
    response, _ = await send(function, upstream=Upstream(reply))
    assert response.status_code == status and set(response.json()) == {"error"}


async def test_an_answer_that_is_not_json_is_not_passed_on() -> None:
    endpoint = manifest()["organizations/list-organizations"]
    response, _ = await send(endpoint, upstream=Upstream(lambda _: httpx.Response(503, text="<html>Bad gateway</html>")))
    assert response.status_code == 502 and response.json()["code"] == "UPSTREAM_ERROR"
    assert "html" not in response.text


async def test_paging_information_is_passed_back() -> None:
    endpoint = manifest()["customers/list-customers"]
    reply = lambda _: httpx.Response(200, json=[], headers={"Content-Range": "0-24/311", "Set-Cookie": "x=1", "X-Internal": "1"})  # noqa: E731
    response, _ = await send(endpoint, upstream=Upstream(reply))
    assert response.headers["content-range"] == "0-24/311"
    assert "set-cookie" not in response.headers and "x-internal" not in response.headers


# ── the log ──────────────────────────────────────────────────────────────────────────────


async def test_one_log_line_per_call_with_no_body_no_token_and_no_key(caplog: pytest.LogCaptureFixture) -> None:
    logger = logging.getLogger("backend.api")
    logger.addHandler(caplog.handler)
    try:
        sign_in = manifest()["authentication/sign-in"]
        await send(sign_in, body={"email": "jordan@example.com", "password": "correct horse battery"})
        await send(manifest()["billing/create-customer-invoice"])
    finally:
        logger.removeHandler(caplog.handler)
    lines = [json.loads(r.getMessage()) for r in caplog.records if r.name == "backend.api"]
    assert [(line["event"], line["endpoint"], line["status"]) for line in lines] == [
        ("api_call", "authentication/sign-in", 200),
        ("api_call", "billing/create-customer-invoice", 200),
    ]
    assert all(set(line) == {"event", "endpoint", "status", "duration_ms"} for line in lines)
    logged = json.dumps(lines)
    for secret in ("correct horse", "jordan@example.com", TOKEN, ANON_KEY, "Consulting services"):
        assert secret not in logged


# ── the app around the routes ────────────────────────────────────────────────────────────


async def test_health_and_the_ai_routes_keep_their_own_error_shape() -> None:
    from tests.fakes import supabase_transport

    asgi = create_app(settings(), model=FakeModel(), http=httpx.AsyncClient(transport=supabase_transport()), jwt_verifier=verifier())
    async with asgi.router.lifespan_context(asgi):
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
            assert (await client.get("/health")).json() == {"ok": True}
            ai = await client.get("/ai/agents")
            assert ai.status_code == 401 and ai.json()["error"]["hint"] == "ROOT-1001"
            invalid = await client.post("/ai/chat", json={"message": "   "}, headers={"Authorization": f"Bearer {USER_TOKEN}"})
            assert invalid.status_code == 422 and invalid.json() == {"error": {"code": None, "message": "The request was not valid."}}
            listed = await client.get("/ai/agents", headers={"Authorization": f"Bearer {USER_TOKEN}"})
            assert listed.status_code == 200 and [a["id"] for a in listed.json()["agents"]] == ["receipt_message", "remittance_match"]


async def test_the_openapi_document_is_served_in_development_only() -> None:
    for environment, status in (("development", 200), ("production", 404)):
        asgi = app_with(Upstream(), AI_ENV=environment, AI_ALLOWED_ORIGINS="https://app.example.com")
        async with asgi.router.lifespan_context(asgi):
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
                assert (await client.get("/openapi.json")).status_code == status
                assert (await client.get("/docs")).status_code == status


def test_the_service_still_holds_no_key_that_bypasses_row_level_security() -> None:
    from app.core.config import Settings

    names = " ".join(Settings.model_fields) + " " + " ".join(str(f.alias) for f in Settings.model_fields.values())
    assert "service_role" not in names.lower()
