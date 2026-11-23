"""
GET /ai/agents (what this person may run) and POST /ai/agents/{agent_id}/run (one contextual button, one agent).
"""

from typing import Any

from fastapi import APIRouter, Header, Request

from ...ai.agents.catalog import RunInput
from ...ai.security.rbac import has_privilege
from ...core.registry_errors import NOT_AVAILABLE, AgentError
from ..schemas.ai import RunRequest
from .ai_context import AiRouteContext


def register(router: APIRouter, ctx: AiRouteContext) -> None:
    gateway, registry, chat = ctx.gateway, ctx.registry, ctx.chat
    usable_agents, run_context = ctx.usable_agents, ctx.run_context

    @router.get("/ai/agents")
    async def list_agents(request: Request, authorization: str | None = Header(default=None)):
        """
        ⚠️ A COURTESY LIST, NOT A GRANT. It tells the app which agents to offer; every run
           route asks the database again. An agent missing here is simply never offered.
        """
        audit: dict[str, Any] = {}

        async def handle() -> dict[str, Any]:
            session = await gateway.open_session(request, gateway.require_token(authorization), audit, limited=False)
            usable = await usable_agents(session)
            audit["offered"] = len(usable)
            return {
                "agents": [
                    {
                        "id": spec.id,
                        "requires": [{"interfaceCode": r.interface_codes[0], "action": r.privilege} for r in spec.requirements],
                    }
                    for spec in usable
                ],
                # True only when an engine is deployed AND there is an agent it could route to.
                "chat": chat is not None and bool(usable),
            }

        return await gateway.respond("ai_agents_list", audit, handle)

    @router.post("/ai/agents/{agent_id}/run")
    async def run_agent(agent_id: str, body: RunRequest, request: Request, authorization: str | None = Header(default=None)):
        audit: dict[str, Any] = {"agent": agent_id}

        async def handle() -> Any:
            token = gateway.require_token(authorization)
            spec = registry.get(agent_id)
            if spec is None:
                raise AgentError(NOT_AVAILABLE, "unknown_agent")

            session = await gateway.open_session(request, token, audit)
            for requirement in spec.requirements:
                if not await has_privilege(session.sb, session.caller.organization_id, requirement):
                    raise AgentError(NOT_AVAILABLE, f"missing:{requirement.interface_codes[0]}:{requirement.privilege}")

            return await spec.run(
                run_context(session, request, audit),
                RunInput(
                    record_ref=body.context.recordRef,
                    question=body.question,
                    file_media_type=body.file.mediaType if body.file else None,
                    file_data=body.file.data if body.file else None,
                    file_consent=body.fileConsent,
                ),
            )

        return await gateway.respond("ai_agent_run", audit, handle)
