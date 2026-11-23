"""
The seam between the chat routes (POST /ai/chat, POST /ai/chat/{id}/decision) and whatever
answers them. The routes own the HTTP side: the token, the caller, the limit, which agents
this person may use, the conversation key, the audit line. A `ChatEngine` owns the rest:
the coordinator, the agents' tools, the model calls and the stored conversation.

⚠️ THERE IS NO ENGINE IN THIS SERVICE YET. `create_app(chat=None)` — the default —
   answers both chat routes with CHAT_NOT_CONFIGURED and reports `chat: false` from
   GET /ai/agents. The engine arrives with the coordinator and the tool gate; nothing in
   api/routes/chat.py changes when it does.
"""

from dataclasses import dataclass, field
from typing import Any, Protocol

from .catalog import AgentSpec
from ...core.config import Settings
from ..security.guardrails import strip_hidden, untrusted_text
from ..security.identity import Caller
from ..tools.reads import UserSupabase


@dataclass(frozen=True)
class PendingAction:
    """
    A write the engine has prepared and NOT performed. It is shown to the person as it is
    here and happens only if they approve it through POST /ai/chat/{id}/decision.
    `fields` are label/value pairs built by code from validated tool arguments.
    """

    id: str
    tool: str
    title: str
    fields: tuple[tuple[str, str], ...] = ()


@dataclass(frozen=True)
class ChatOutcome:
    text: str
    # Labels of the records the answer rests on — from tool results, never from the model.
    evidence: tuple[str, ...] = ()
    pending: PendingAction | None = None
    # Which agent answered; an id from the registry, for the audit line and the panel.
    agent: str | None = None


@dataclass
class ChatTurn:
    thread_key: str
    caller: Caller
    sb: UserSupabase
    # The agents this caller holds every requirement for. Never the whole registry: an
    # engine routes among these and must not reach for one that is not here.
    agents: tuple[AgentSpec, ...]
    message: str
    settings: Settings
    # Display context from the screen the person is on. It tells the engine where they are;
    # it authorizes nothing.
    screen_code: str | None = None
    record_ref: str | None = None
    record_label: str | None = None
    # Facts for the audit line. Ids, counts, tokens and reasons only — never content.
    audit: dict[str, Any] = field(default_factory=dict)


@dataclass
class ChatDecision:
    thread_key: str
    caller: Caller
    sb: UserSupabase
    agents: tuple[AgentSpec, ...]
    action_id: str
    approved: bool
    settings: Settings
    audit: dict[str, Any] = field(default_factory=dict)


class ChatEngine(Protocol):
    """
    What api/routes/chat.py needs from a chat implementation.

    - Refuse with `AgentError` (core/registry_errors.py) and the route renders it; a decision for an
      action that is not waiting is `AgentError(NO_PENDING_ACTION)`.
    - `decide` is called at most once per approval the person gives, but a retried request
      can repeat it: performing the same approved action twice must be impossible.
    - Use `turn.sb` for every read and write, so RLS and the admin.fn_* guards decide.
      It is also the guardrail: `sb.rpc` calls only what guardrails.Policy lists, and a
      write only inside an approved decision. An engine has no other way to the database.
    - A pending action's tool must be in the policy's `approvable_tools`, or the route
      refuses to show it. No tool sends, posts, pays, approves or deletes (guardrails.py).
    """

    async def send(self, turn: ChatTurn) -> ChatOutcome: ...

    async def decide(self, decision: ChatDecision) -> ChatOutcome: ...


def outcome_body(conversation_id: str, outcome: ChatOutcome) -> dict[str, Any]:
    """
    An engine's outcome as the wire body.

    ⚠️ CLEANED HERE, WHATEVER THE ENGINE DID. Evidence labels and an action's fields are
       built from database rows, so they go through guardrails.untrusted_text like every
       other field this service shows; the reply text keeps its line breaks but loses
       hidden characters. api/routes/chat.py has already checked that the pending tool is approvable
       (Policy.check_pending_tool) before this is called.
    """
    labels = [label for label in (untrusted_text(e, 200) for e in outcome.evidence) if label]
    body: dict[str, Any] = {
        "conversationId": conversation_id,
        "status": "awaiting_decision" if outcome.pending else "complete",
        "message": strip_hidden(outcome.text),
        "evidence": [{"label": label} for label in dict.fromkeys(labels)],
    }
    if outcome.agent:
        body["agent"] = outcome.agent
    if outcome.pending:
        body["pendingAction"] = {
            "id": outcome.pending.id,
            "tool": outcome.pending.tool,
            "title": untrusted_text(outcome.pending.title, 200) or "",
            "fields": [
                {"label": untrusted_text(label, 80) or "", "value": untrusted_text(value, 500) or ""}
                for label, value in outcome.pending.fields
            ],
        }
    return body
