"""
How every documented route does its work: `forward`.

A route in app/api/ validates its request, then calls the thing the API reference documents
for it — the database function, the table, the Edge Function or Supabase Auth — AS THE
SIGNED-IN USER, and returns that answer unchanged. The business logic is the logic the app
already runs: the SQL functions in supabase/migrations and the functions in
supabase/functions. Nothing is re-implemented here.

⚠️ WHY THE LOGIC IS NOT COPIED INTO PYTHON. A second implementation of posting, numbering,
   settlement or access rules would be a second answer to "what does this endpoint do", and
   the two would drift. It would also need a key that can bypass Row Level Security, and
   this service must never hold one (core/config.py). Called with the user's own token, the
   database decides exactly as it does for the browser: RLS, the active organization and
   the admin.fn_* guards all apply.

⚠️ WHAT THIS SERVICE CONTROLS, AND WHAT THE CALLER CANNOT:
   - the address: the configured project plus the DOCUMENTED path of this endpoint. No part
     of it comes from the request.
   - `apikey`: this service's own configured public key, never the header the caller sent
     (core/dependencies.py has already checked that the two are the same key).
   - the profile header: the documented product area for this endpoint.
   - `Prefer`: only `return=representation` or `return=minimal`. Anything else — notably
     `resolution=merge-duplicates`, which would turn "create" into "create or overwrite" —
     is refused.
   The caller supplies their own token, the validated body, and the query the route passes on.

⚠️ NO BODY IS EVER LOGGED. One line per call: which endpoint, the status that came back,
   how long it took. Sign-in sends a password through here.
"""

import json
import logging
import time
from collections.abc import Iterable
from typing import Any

import httpx
from fastapi import Request
from fastapi.responses import JSONResponse, Response
from pydantic import BaseModel

from .documented import manifest
from .errors import ApiError

api_log = logging.getLogger("backend.api")
if not api_log.handlers:
    # Its own handler so the line is written whatever the server's log config is.
    _handler = logging.StreamHandler()
    _handler.setFormatter(logging.Formatter("%(message)s"))
    api_log.addHandler(_handler)
    api_log.setLevel(logging.INFO)
    api_log.propagate = False

ALLOWED_PREFER = frozenset({"return=representation", "return=minimal"})
# An Edge Function that creates an organization or an employee does several steps in one call.
FUNCTION_TIMEOUT_SECONDS = 60.0
# Response headers worth passing back: paging information and which preference was honoured.
PASSED_BACK = ("content-range", "preference-applied")


def _payload(body: Any) -> Any:
    """
    The validated body as JSON. `exclude_unset` keeps the difference between "not sent" and
    "sent as null": an optional parameter the caller left out is left out, so the database
    function's own default applies.
    """
    if isinstance(body, BaseModel):
        return body.model_dump(mode="json", exclude_unset=True)
    return body


def _prefer(request: Request) -> str | None:
    received = request.headers.get("prefer")
    if received is None:
        return None
    preferences = [part.strip() for part in received.split(",") if part.strip()]
    if not preferences or any(part not in ALLOWED_PREFER for part in preferences):
        raise ApiError(
            400,
            "This Prefer header is not accepted.",
            code="INVALID_REQUEST",
            hint="Use Prefer: return=representation to get the saved record back.",
        )
    return ", ".join(preferences)


def _relay(upstream: httpx.Response) -> Response:
    """The answer, unchanged: same status, same JSON. Error bodies are already in the reference's shapes."""
    passed = {name: upstream.headers[name] for name in PASSED_BACK if name in upstream.headers}
    if upstream.status_code == 204 or not upstream.content:
        return Response(status_code=upstream.status_code, headers=passed)
    try:
        data = upstream.json()
    except ValueError as exc:
        # An HTML error page from an edge proxy, for instance. Never passed on as-is.
        raise ApiError(
            502,
            "The service answered in a form this API does not pass on.",
            code="UPSTREAM_ERROR",
            details={"status": upstream.status_code},
        ) from exc
    return JSONResponse(data, status_code=upstream.status_code, headers=passed)


async def forward(
    request: Request,
    endpoint: str,
    *,
    body: Any = None,
    query: Iterable[tuple[str, str]] = (),
) -> Response:
    """
    Calls what `endpoint` documents (an id in core/documented_endpoints.json), as the
    signed-in user, and returns the answer. `body` is the route's validated model or a
    dict; `query` is exactly what goes on the query string.
    """
    entry = manifest()[endpoint]
    settings = request.app.state.settings
    method, path = entry["method"], entry["path"]

    headers = {"apikey": settings.supabase_anon_key}
    if entry["needs_access_token"]:
        # Present and well-formed: core/dependencies.require_access_token ran before the route.
        headers["Authorization"] = "Bearer " + request.headers["authorization"][7:].strip()
    if entry["profile_header"]:
        headers[entry["profile_header"]] = entry["profile"]
    is_table = path.startswith("/rest/v1/") and "/rpc/" not in path
    if is_table and method in ("POST", "PATCH"):
        prefer = _prefer(request)
        if prefer:
            headers["Prefer"] = prefer

    payload = _payload(body)
    if payload is None and "/rpc/" in path:
        payload = {}  # a function with no parameters is still called with a JSON object

    started = time.monotonic()
    line: dict[str, Any] = {"event": "api_call", "endpoint": endpoint}
    try:
        upstream = await request.app.state.http.request(
            method,
            settings.supabase_url.rstrip("/") + path,
            params=list(query),
            json=payload,
            headers=headers,
            timeout=FUNCTION_TIMEOUT_SECONDS if path.startswith("/functions/v1/") else httpx.USE_CLIENT_DEFAULT,
        )
        line["status"] = upstream.status_code
    except httpx.HTTPError as exc:
        timed_out = isinstance(exc, httpx.TimeoutException)
        line.update(outcome="timeout" if timed_out else "unreachable", error=type(exc).__name__)
        # ⚠️ NOT "NOTHING WAS SAVED". A call that timed out may have completed. The message
        #    says what is known: no answer came back.
        raise ApiError(
            504 if timed_out else 502,
            "No answer came back from the service. If this was a change, check whether it took effect before sending it again.",
            code="UPSTREAM_TIMEOUT" if timed_out else "UPSTREAM_UNAVAILABLE",
        ) from exc
    finally:
        line["duration_ms"] = round((time.monotonic() - started) * 1000)
        api_log.info(json.dumps(line))
    return _relay(upstream)
