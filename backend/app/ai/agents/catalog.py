"""
The agent catalog: what an agent is (AgentSpec), what it is given (RunContext, RunInput),
and the one registry of agents this service runs (AGENTS). One file per agent beside it.
"""

from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field
from typing import Any

from ...core.config import Settings
from ...models.llm import StructuredModel
from ..security.identity import Caller
from ..security.rbac import Requirement
from ..tools.reads import UserSupabase
from .receipt_message import run_receipt_message
from .remittance_match import run_remittance_match

AgentResult = dict[str, Any]


@dataclass
class RunContext:
    caller: Caller
    sb: UserSupabase
    model: StructuredModel
    settings: Settings
    # Facts for the audit line. Ids, counts, hashes and reasons only — never content.
    audit: dict[str, Any] = field(default_factory=dict)


@dataclass(frozen=True)
class RunInput:
    record_ref: str | None
    question: str
    file_media_type: str | None
    file_data: str | None
    file_consent: bool


@dataclass(frozen=True)
class AgentSpec:
    """
    One agent. `id` and the interface in `requirements` must match the frontend registry
    (src/features/mfin/ai/agent-registry.ts); tests/ai/test_registry_parity.py reads that file
    and fails if they drift. The frontend list decides what is OFFERED; this one decides
    what RUNS, after rbac.has_privilege has said yes to every requirement.
    """

    id: str
    requirements: tuple[Requirement, ...]
    run: Callable[[RunContext, RunInput], Awaitable[AgentResult]]


# One interface per requirement (rbac.has_privilege). Receipts READ is the floor for both:
# they read receipts and nothing else, the same records the Receipts screen shows.
RECEIPTS_READ = Requirement(("MFIN_MI_RECEIPT",), "READ")

AGENTS: dict[str, AgentSpec] = {
    spec.id: spec
    for spec in (
        AgentSpec("receipt_message", (RECEIPTS_READ,), run_receipt_message),
        AgentSpec("remittance_match", (RECEIPTS_READ,), run_remittance_match),
    )
}
