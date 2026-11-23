"""
What every /ai/ route module shares, built once per app by build_ai_router (routes/__init__.py):
the settings, the agent registry, the gateway, the chat engine, the report date and the policy.
"""

from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, date, datetime
from typing import Any

from fastapi import Request

from ...ai.agents.catalog import AgentSpec, RunContext
from ...ai.agents.executor import ChatEngine
from ...ai.security.guardrails import Policy
from ...ai.security.rbac import held
from ...core.config import Settings
from ...core.dependencies import Gateway, Session


def _utc_today() -> date:
    return datetime.now(UTC).date()


@dataclass
class AiRouteContext:
    settings: Settings
    registry: dict[str, AgentSpec]
    gateway: Gateway
    chat: ChatEngine | None
    today: Callable[[], date]
    policy: Policy

    async def usable_agents(self, session: Session) -> tuple[AgentSpec, ...]:
        """
        The agents this caller holds EVERY requirement for, in registry order. One answer,
        used by the list route and by chat: what is listed is what the coordinator may route to.
        """
        registry = self.registry
        granted = await held(session.sb, session.caller.organization_id, [r for spec in registry.values() for r in spec.requirements])
        return tuple(spec for spec in registry.values() if all(r in granted for r in spec.requirements))

    def run_context(self, session: Session, request: Request, audit: dict[str, Any]) -> RunContext:
        settings = self.settings
        return RunContext(caller=session.caller, sb=session.sb, model=request.app.state.model, settings=settings, audit=audit)
