"""
The headers every documented endpoint takes, as FastAPI dependencies, so each one appears
in the OpenAPI document exactly as the API reference lists it
(https://druthion-one-docs.netlify.app/apis/get-started/authentication):

  apikey            the environment's public API key          every call
  Authorization     Bearer <access token>                     every call except sign-in and refresh
  Content-Profile   admin | wfo | mfin                        POST, PATCH, DELETE under /rest/v1/
  Accept-Profile    admin | wfo | mfin                        GET under /rest/v1/

⚠️ THE API KEY MUST BE THIS SERVICE'S OWN PUBLIC KEY. `require_api_key` compares the header
   with the configured key and refuses any other. The key is public, so this is not a
   secret check; it is what guarantees that the only key this service ever sends on is the
   one it was configured with (core/upstream.py), whatever a caller puts in the header.

⚠️ THE ACCESS TOKEN IS VERIFIED HERE, AND AGAIN WHERE IT IS USED. `require_access_token`
   runs the edge's JWT check (ai/security/auth.py): signed by the project's Supabase Auth,
   for a signed-in user, not expired. A token that fails is refused before any call is
   made. The route then sends the same token on (core/upstream.py), where Supabase Auth,
   Row Level Security and the admin.fn_* guards verify it again and decide what it may do.
   Nothing here trusts a claim to grant anything.
"""

import hmac
from collections.abc import Callable, Coroutine
from typing import Any

from fastapi import Header, Request

from .errors import ApiError
from ..ai.security.auth import TokenRejected
import json
import logging
import time
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from fastapi import Request
from fastapi.responses import JSONResponse
from .config import Settings
from .registry_errors import NOT_AVAILABLE, NOT_SIGNED_IN, RATE_LIMITED, SYSTEM, AgentError, error_body
from ..ai.security.guardrails import DEFAULT_POLICY, GuardrailViolation, Policy
from ..ai.security.identity import Caller, resolve_caller
from .ratelimit import SlidingWindowLimiter
from ..ai.tools.reads import DataAccessError, UserSupabase
from ..ai.observability.audit import audit_log


async def require_api_key(
    request: Request,
    apikey: str | None = Header(default=None, description="Your environment's public API key."),
) -> str:
    if not apikey or not apikey.strip():
        raise ApiError(401, "No API key found in request", code="NO_API_KEY", hint="Send the apikey header.")
    expected = request.app.state.settings.supabase_anon_key
    if not hmac.compare_digest(apikey.strip().encode(), expected.encode()):
        raise ApiError(401, "Invalid API key", code="INVALID_API_KEY", hint="Use your environment's public API key.")
    return apikey


async def require_access_token(
    request: Request,
    authorization: str | None = Header(default=None, description="Your access token, sent as `Bearer <token>`. Get one from Sign in."),
) -> str:
    if not authorization or not authorization.lower().startswith("bearer ") or not authorization[7:].strip():
        raise ApiError(
            401,
            "Not signed in. Your access token is missing or has expired.",
            code="NOT_SIGNED_IN",
            hint="Send Authorization: Bearer <access token>. Refresh the token if it has expired.",
        )
    token = authorization[7:].strip()
    try:
        await request.app.state.jwt_verifier.verify(token)
    except TokenRejected as exc:
        raise token_refusal(exc) from exc
    return token


def token_refusal(exc: TokenRejected) -> ApiError:
    """How a rejected token is answered on the documented API. `exc.reason` is never shown."""
    if exc.kind == "expired":
        # The reference's own wording for this case.
        return ApiError(401, "JWT expired", code="JWT_EXPIRED", hint="Refresh your token and send the request again.")
    if exc.kind == "unavailable":
        return ApiError(503, "Your sign-in could not be checked right now. Try again shortly.", code="AUTH_UNAVAILABLE")
    return ApiError(401, "Invalid JWT", code="JWT_INVALID", hint="Sign in again to get a new access token.")


def _profile(header: str, value: str, *, status: int, message: str) -> Callable[..., Coroutine[Any, Any, str]]:
    async def check(
        received: str | None = Header(default=None, alias=header, description=f"The product area this call belongs to. Use `{value}`."),
    ) -> str:
        if received != value:
            raise ApiError(status, message, code="PROFILE_HEADER", hint=f"Send {header}: {value}.")
        return value

    return check


def rpc_profile(value: str) -> Callable[..., Coroutine[Any, Any, str]]:
    """`Content-Profile` on a POST to /rest/v1/rpc/. Missing or wrong is the reference's 404: the function is not found in that product area."""
    return _profile(
        "Content-Profile", value, status=404, message="Could not find the function. Check the parameter names and the Content-Profile header."
    )


def write_profile(value: str) -> Callable[..., Coroutine[Any, Any, str]]:
    """`Content-Profile` on a POST, PATCH or DELETE to a /rest/v1/ table. Missing or wrong is the reference's 406."""
    return _profile("Content-Profile", value, status=406, message="This product area is not available. Check the Content-Profile header.")


def read_profile(value: str) -> Callable[..., Coroutine[Any, Any, str]]:
    """`Accept-Profile` on a GET to a /rest/v1/ table. Missing or wrong is the reference's 406."""
    return _profile("Accept-Profile", value, status=406, message="This product area is not available. Check the Accept-Profile header.")


# ── The AI routes' gateway (was app/ai/gateway.py) ───────────────────────────────────────


def bearer(authorization: str | None) -> str | None:
    if not authorization or not authorization.lower().startswith("bearer "):
        return None
    token = authorization[7:].strip()
    return token or None


@dataclass(frozen=True)
class Session:
    """One verified request: who is asking, and a database client that is them."""

    sb: UserSupabase
    caller: Caller


class Gateway:
    """
    What every /ai/* route does before and after its own work, in one place: take the
    bearer token, turn it into a caller, apply the per-user limit, map every failure to the
    registry's wire shape, and write the one audit line.

    ⚠️ THE TOKEN IS VERIFIED, AND THE USER AND ORGANIZATION COME FROM THE DATABASE.
       `open_session` runs the edge's JWT check (ai/security/auth.py) and trusts no claim
       in the token for anything: Auth's /user endpoint says whether the session is good, and
       admin.fn_current_identity_and_access (called with that same token) says who it is
       and which organization is active. See identity.resolve_caller for why claims are
       not read.

    ⚠️ A ROUTE THAT SKIPS `respond` HAS NO AUDIT LINE AND NO ERROR MAPPING. Every route in
       api/routes/ runs its body inside it; a new route must too.
    """

    def __init__(self, settings: Settings, limiter: SlidingWindowLimiter, policy: Policy = DEFAULT_POLICY):
        self._settings = settings
        self._limiter = limiter
        self._policy = policy

    @staticmethod
    def require_token(authorization: str | None) -> str:
        token = bearer(authorization)
        if token is None:
            raise AgentError(NOT_SIGNED_IN, "no_token")
        return token

    async def open_session(
        self, request: Request, token: str, audit: dict[str, Any], *, limited: bool = True, approved_write: bool = False
    ) -> Session:
        """
        `limited=False` is for reads that cost no model call (the agent list). The limit is
        a cost guard on AI requests (MFIN-8002), and a screen that lists its agents on every
        mount must not spend the budget the person needs for the runs themselves.

        ⚠️ `approved_write=True` HAS ONE CALLER: the decision route, and only when the
           person's decision is "approve". Every other session gets a database client that
           cannot call a write function even if the policy lists one.
        """
        # The edge's JWT check first: a forged, expired or anonymous token costs no database call.
        try:
            await request.app.state.jwt_verifier.verify(token)
        except TokenRejected as exc:
            raise AgentError(SYSTEM if exc.kind == "unavailable" else NOT_SIGNED_IN, f"jwt_{exc.reason}") from exc
        sb = UserSupabase(self._settings, token, request.app.state.http, policy=self._policy, approved_write=approved_write)
        caller = await resolve_caller(sb)
        audit.update(user=caller.auth_user_id, organization=caller.organization_id)
        if limited and not self._limiter.allow(caller.auth_user_id):
            raise AgentError(RATE_LIMITED, "rate_limited")
        return Session(sb=sb, caller=caller)

    async def respond(self, event: str, audit: dict[str, Any], handler: Callable[[], Awaitable[Any]]) -> Any:
        started = time.monotonic()
        try:
            result = await handler()
            audit.setdefault("outcome", "complete")
            return result
        except AgentError as exc:
            audit.update(outcome="refused", reason=exc.reason, code=exc.error.code)
            return JSONResponse(error_body(exc.error), status_code=exc.error.status)
        except GuardrailViolation as exc:
            # ⚠️ BLOCKED, NOT FAILED. The call was refused before it was made, so "nothing
            #    was saved" is exactly true. The reason names what was attempted and goes to
            #    the audit line and the error log; the person sees only the catch-all.
            audit.update(outcome="blocked", reason=f"guardrail:{exc.reason}", code=SYSTEM.code)
            logging.getLogger("ai_service").error("%s blocked by a guardrail: %s", event, exc.reason)
            return JSONResponse(error_body(SYSTEM), status_code=SYSTEM.status)
        except DataAccessError as exc:
            # A read RLS or a guard refused mid-run is "not for you", never an empty answer.
            denied = exc.status in (401, 403) or exc.code in ("28000", "42501")
            error = NOT_AVAILABLE if denied else SYSTEM
            audit.update(outcome="refused" if denied else "error", reason=f"data:{exc.status}:{exc.code}", code=error.code)
            return JSONResponse(error_body(error), status_code=error.status)
        except Exception as exc:  # noqa: BLE001 — the last line: log the type, show the registry's catch-all
            audit.update(outcome="error", reason=type(exc).__name__, code=SYSTEM.code)
            logging.getLogger("ai_service").exception("%s failed", event)
            return JSONResponse(error_body(SYSTEM), status_code=SYSTEM.status)
        finally:
            audit["duration_ms"] = round((time.monotonic() - started) * 1000)
            # ⚠️ ONE LINE PER RUN, AND NO CONTENT IN IT: no question, no draft, no file, no
            #    figure — who, which agent, which record id, file hash, tokens, outcome.
            audit_log.info(json.dumps({"event": event, **audit}, default=str))
