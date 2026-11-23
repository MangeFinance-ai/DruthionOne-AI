"""
POST /ai/chat and POST /ai/chat/{conversation_id}/decision: the conversation, and the one pause for a write.
"""

import uuid
from typing import Any

from fastapi import APIRouter, Header, Path, Request

from ...ai.agents.catalog import AgentSpec
from ...ai.agents.executor import ChatDecision, ChatEngine, ChatOutcome, ChatTurn, outcome_body
from ...ai.memory.thread_store import thread_key
from ...core.dependencies import Session
from ...core.registry_errors import CHAT_NOT_CONFIGURED, NOT_AVAILABLE, AgentError
from ..schemas.ai import UUID_PATTERN, ChatRequest, DecisionRequest
from .ai_context import AiRouteContext


def register(router: APIRouter, ctx: AiRouteContext) -> None:
    gateway, chat, settings, policy = ctx.gateway, ctx.chat, ctx.settings, ctx.policy
    usable_agents = ctx.usable_agents

    def shown(conversation_id: str, outcome: ChatOutcome, audit: dict[str, Any]) -> dict[str, Any]:
        """
        ⚠️ AN ENGINE'S OUTCOME IS CHECKED BEFORE IT IS SHOWN. A pending action is a request
           for a person's approval; one for a tool the policy does not list is never put in
           front of them — a steered model must not be able to ask for a click.
        """
        if outcome.pending:
            policy.check_pending_tool(outcome.pending.tool)
        audit.update(agent=outcome.agent, outcome="awaiting_decision" if outcome.pending else "complete")
        return outcome_body(conversation_id, outcome)

    async def chat_session(
        request: Request, authorization: str | None, audit: dict[str, Any], *, approved_write: bool = False
    ) -> tuple[Session, tuple[AgentSpec, ...], ChatEngine]:
        session = await gateway.open_session(request, gateway.require_token(authorization), audit, approved_write=approved_write)
        # After the session, so an unauthenticated caller learns nothing about the deployment.
        if chat is None:
            raise AgentError(CHAT_NOT_CONFIGURED, "chat_not_configured")
        usable = await usable_agents(session)
        if not usable:
            # ⚠️ NO AGENT, NO CHAT. The coordinator routes to agents this person may use; with
            #    none, the engine is not called at all — a model with no tools would answer
            #    from its own knowledge, which is exactly what this service never shows.
            raise AgentError(NOT_AVAILABLE, "no_usable_agent")
        return session, usable, chat

    @router.post("/ai/chat")
    async def chat_turn(body: ChatRequest, request: Request, authorization: str | None = Header(default=None)):
        audit: dict[str, Any] = {}

        async def handle() -> dict[str, Any]:
            session, usable, engine = await chat_session(request, authorization, audit)
            conversation_id = (body.conversationId or str(uuid.uuid4())).lower()
            audit["conversation"] = conversation_id
            outcome = await engine.send(
                ChatTurn(
                    thread_key=thread_key(session.caller, conversation_id),
                    caller=session.caller,
                    sb=session.sb,
                    agents=usable,
                    message=body.message,
                    settings=settings,
                    screen_code=body.context.screenCode if body.context else None,
                    record_ref=body.context.recordRef if body.context else None,
                    record_label=body.context.recordLabel if body.context else None,
                    audit=audit,
                )
            )
            return shown(conversation_id, outcome, audit)

        return await gateway.respond("ai_chat", audit, handle)

    @router.post("/ai/chat/{conversation_id}/decision")
    async def chat_decision(
        body: DecisionRequest,
        request: Request,
        conversation_id: str = Path(pattern=UUID_PATTERN),
        authorization: str | None = Header(default=None),
    ):
        """
        ⚠️ THE ONLY WAY A WRITE HAPPENS. An engine prepares an action and stops
           (`pendingAction` in the chat response); nothing is performed until the person
           sends "approve" here, with their own token, for that action id. "reject" discards it.
        """
        conversation_id = conversation_id.lower()
        audit: dict[str, Any] = {"conversation": conversation_id, "action": body.actionId, "decision": body.decision}

        async def handle() -> dict[str, Any]:
            # The one session in the service that may write, and only on "approve".
            session, usable, engine = await chat_session(request, authorization, audit, approved_write=body.decision == "approve")
            outcome = await engine.decide(
                ChatDecision(
                    thread_key=thread_key(session.caller, conversation_id),
                    caller=session.caller,
                    sb=session.sb,
                    agents=usable,
                    action_id=body.actionId,
                    approved=body.decision == "approve",
                    settings=settings,
                    audit=audit,
                )
            )
            return shown(conversation_id, outcome, audit)

        return await gateway.respond("ai_chat_decision", audit, handle)
