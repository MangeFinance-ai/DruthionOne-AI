from dataclasses import dataclass

from ...core.registry_errors import NO_ORGANIZATION, NOT_AVAILABLE, NOT_SIGNED_IN, AgentError
from .guardrails import untrusted_text
from ..tools.reads import DataAccessError, UserSupabase


@dataclass(frozen=True)
class Caller:
    auth_user_id: str
    organization_id: int
    organization_name: str | None


async def resolve_caller(sb: UserSupabase) -> Caller:
    """
    Who is asking, and in which organization — answered by the database, never by the request.

    ⚠️ NOT FROM JWT CLAIMS. The AI program's first draft read `app_metadata.organization_id`
       from the token, which was a guess (START HERE §6, assumption 1). This calls
       admin.fn_current_identity_and_access with the user's own token — the same
       caller-bound read AuthContext uses — which also refuses an unusable account and a
       session that must change its temporary password, so those states are refused here
       without a second check.
    """
    user = await sb.get_auth_user()
    if not user or not user.get("id"):
        raise AgentError(NOT_SIGNED_IN)

    try:
        # Unscoped first: it reports which organization the server considers active.
        overview = await sb.rpc("admin", "fn_current_identity_and_access", {"p_organization_id": None})
        organization_id = ((overview or {}).get("active_context") or {}).get("active_organization_id")
        if organization_id is None:
            raise AgentError(NO_ORGANIZATION)
        snapshot = await sb.rpc("admin", "fn_current_identity_and_access", {"p_organization_id": organization_id})
    except DataAccessError as exc:
        raise AgentError(NOT_AVAILABLE, "identity_read_failed") from exc

    if not snapshot or not snapshot.get("has_access"):
        raise AgentError(NOT_AVAILABLE, "no_access_in_organization")

    organization_name = next(
        (o.get("organization_name") for o in snapshot.get("organizations") or [] if o.get("organization_id") == organization_id),
        None,
    )
    principal = snapshot.get("principal") or {}
    return Caller(
        auth_user_id=str(principal.get("auth_user_id") or user["id"]),
        organization_id=int(organization_id),
        organization_name=untrusted_text(organization_name, 200),
    )
