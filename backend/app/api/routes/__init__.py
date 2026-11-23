"""
The HTTP routes. Thin controllers: each validates its request, checks the caller through
core/dependencies.py, and hands the work to ai/ (AI routes) or core/upstream.py (documented API).

  agents.py        GET /ai/agents, POST /ai/agents/{agent_id}/run
  chat.py          POST /ai/chat, POST /ai/chat/{conversation_id}/decision
  import_bills.py  POST /ai/import/ap-bill/extract
  reports.py       POST /ai/reports/propose
  ai_context.py    what those four share
  platform/        the 62 documented endpoints (/auth/v1, /rest/v1, /functions/v1), one module per group

`build_ai_router` assembles the /ai/ routes; platform.DOCUMENTED_ROUTERS lists the rest.
"""

from collections.abc import Callable
from datetime import date

from fastapi import APIRouter

from ...ai.agents.catalog import AGENTS, AgentSpec
from ...ai.agents.executor import ChatEngine
from ...ai.security.guardrails import DEFAULT_POLICY, Policy, check_agent_ids
from ...core.config import Settings
from ...core.dependencies import Gateway
from ...core.ratelimit import SlidingWindowLimiter
from . import agents as agents_routes
from . import chat as chat_routes
from . import import_bills as import_bills_routes
from . import reports as reports_routes
from .ai_context import AiRouteContext, _utc_today


def build_ai_router(
    settings: Settings,
    *,
    agents: dict[str, AgentSpec] | None = None,
    chat: ChatEngine | None = None,
    today: Callable[[], date] | None = None,
    policy: Policy = DEFAULT_POLICY,
) -> APIRouter:
    """
    Every /ai/* route, as a router the backend mounts (app/main.py).

    `chat` is the engine behind POST /ai/chat (ai/agents/executor.py). There is none yet, so production
    passes nothing and both chat routes answer CHAT_NOT_CONFIGURED.

    `today` is the date relative report periods are resolved against. It is the service's
    UTC date: an organization's own "today" can differ by a day around midnight, which is
    why /ai/reports/propose returns the actual dates for the person to see before they run.

    `policy` is what the database client may call and which writes a person may be asked to
    approve (ai/security/guardrails.py). Production never passes one: the default allows no write.

    ⚠️ THE APP THAT INCLUDES THIS ROUTER OWES IT THREE THINGS: `ai_resources` in its
       lifespan, `install_body_limit`, and `invalid_request_response` for a
       RequestValidationError on an /ai/ path. app/main.py does all three.
    """
    registry = agents if agents is not None else AGENTS
    check_agent_ids(registry)
    gateway = Gateway(settings, SlidingWindowLimiter(settings.rate_limit_per_minute), policy)
    today = today or _utc_today
    router = APIRouter(tags=["AI"])
    ctx = AiRouteContext(settings=settings, registry=registry, gateway=gateway, chat=chat, today=today, policy=policy)
    # In the order the routes were always registered: agents, chat, import, reports.
    for module in (agents_routes, chat_routes, import_bills_routes, reports_routes):
        module.register(router, ctx)
    return router
