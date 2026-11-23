"""
The service's guardrails, in one module so there is one place to read what the model can
never cause — whatever a document, a database field, a user's message or the model itself says.

1. DOCUMENT TEXT IS UNTRUSTED DATA.
   - A file reaches the model only with UNTRUSTED_DOCUMENT_RULE in the system prompt
     (`GuardedModel` refuses the call otherwise).
   - Text that came out of a file or a database field is shown through `untrusted_text`:
     one line, hidden characters removed, length capped. It is displayed; it is never an
     instruction, an id, a link or a database filter.
   - Text placed inside a delimited block of a prompt goes through `as_data`, so it cannot
     close the block and speak as the system.
   - Prose the model writes for a person to send is checked with `has_link`: a link or an
     address the model made up is not something a receipt says.

2. NO SEND, POST OR PAY TOOLS.
   - The database client can call only the functions a `Policy` lists (`check_rpc`), and it
     has no insert, update or delete. A function that writes is callable only inside an
     approved decision.
   - A name with a verb in FORBIDDEN_VERBS can never be listed as a tool or a write, and a
     pending action an engine returns is shown only if its tool is in `approvable_tools`.
   - The default policy lists NO write and NO approvable tool: the service is read-and-propose.

3. INJECTION TESTS PER AGENT. tests/security/test_injection.py runs a corpus of injection text
   through every agent and route, and fails if one is added without a case there.

A guardrail that trips raises `GuardrailViolation`. gateway.respond turns it into the
registry's catch-all (nothing was saved — the call was never made) and records the reason
on the audit line as `guardrail:<reason>`.
"""

import re
import unicodedata
from dataclasses import dataclass
from typing import Any, TypeVar

from pydantic import BaseModel

from ...core.config import Effort
from ...models.llm import ModelReply, StructuredModel
from ..prompts.base_rules import UNTRUSTED_DOCUMENT_RULE

T = TypeVar("T", bound=BaseModel)


class GuardrailViolation(Exception):
    """Something tried to cross a guardrail. `reason` is for the audit line only, never shown."""

    def __init__(self, reason: str):
        super().__init__(reason)
        self.reason = reason


# ── 1. Untrusted text ────────────────────────────────────────────────────────────────────


# Characters that change what a reader sees without being seen: direction overrides and
# isolates, zero-width space, word joiner, BOM, soft hyphen, and the Unicode "tag" block
# (invisible copies of ASCII, used to smuggle instructions). U+200C and U+200D are NOT
# here: they are zero-width too, but Persian and Indic scripts need them to render.
_HIDDEN = re.compile("[­؜​‎‏‪-‮⁠-⁩﻿\U000e0000-\U000e007f]")


def strip_hidden(text: str) -> str:
    """`text` without invisible and control characters. Newlines and tabs are kept."""
    visible = _HIDDEN.sub("", text)
    return "".join(ch for ch in visible if ch in "\n\t" or unicodedata.category(ch) not in ("Cc", "Cs", "Co"))


def untrusted_text(value: object, limit: int = 200) -> str | None:
    """
    Text from a file or a database field, made safe to SHOW: hidden characters removed,
    all whitespace (newlines included) collapsed to single spaces, and capped at `limit`.
    None when nothing visible is left.

    ⚠️ SAFE TO SHOW IS ALL THIS MAKES IT. The result is still someone else's words. It
       goes into a response field that the app renders as plain text, and nowhere else:
       not into a filter, not into an id, not into a prompt as an instruction.
    """
    if value is None:
        return None
    text = " ".join(strip_hidden(str(value)).split())
    if not text:
        return None
    return text if len(text) <= limit else text[: limit - 1] + "…"


def as_data(text: str) -> str:
    """
    Text that is about to sit inside a `<tag>…</tag>` block of a prompt. Angle brackets
    become look-alikes, so the text cannot close its block or open one of its own.
    """
    return strip_hidden(text).replace("<", "‹").replace(">", "›")


_LINK = re.compile(
    r"https?://|www\.|\S@\S"  # a URL, or anything shaped like an address
    r"|\b[a-z0-9-]+\.(?:com|net|org|io|co|in|us|uk|biz|info|app|dev|xyz|me|ai|ru|cn|link|click|top|site|online|live|example)\b",
    re.IGNORECASE,
)


def has_link(text: str) -> bool:
    """
    Whether prose contains a URL, an email address or a bare domain.

    ⚠️ FOR TEXT THE MODEL WROTE, WITH ITS PLACEHOLDERS ALREADY REMOVED. An address that
       comes from a placeholder is the record's own; one the model typed is invented. A
       false positive costs nothing but the model's wording — the caller falls back to
       its fixed template.
    """
    return bool(_LINK.search(text))


# ── 2. What may be called ────────────────────────────────────────────────────────────────

# Verbs that move money, change a ledger for good, speak for the organization, or decide
# for a person. Matched against whole words of a name (`list_posting_batches` is fine;
# `post_journal` is not).
FORBIDDEN_VERBS = frozenset(
    {"send", "email", "mail", "notify", "post", "pay", "transfer", "refund", "remit", "approve", "confirm", "void", "reverse", "delete", "submit", "issue"}
)


def forbidden_verbs(name: str) -> set[str]:
    return set(re.split(r"[^a-z]+", name.lower())) & FORBIDDEN_VERBS


@dataclass(frozen=True)
class Policy:
    """
    Everything the service may call in the database, and every write a person may be asked
    to approve.

    ⚠️ ADDING TO A POLICY IS A REVIEWED ACT. tests/security/test_guardrails.py pins DEFAULT_POLICY's
       contents, so a new function or tool shows up as a failing test with its name in it.
       A read function belongs here when a tool that reads it lands, with the privilege
       that tool checks; a write belongs here only with the approval flow that gates it.

    ⚠️ AND SOME NAMES CAN NEVER BE ADDED. A write function or a tool whose name carries a
       FORBIDDEN_VERBS word is refused when the policy is built — at import, for the
       default — so "send_reminder" cannot be allowed by editing a list.
    """

    read_rpcs: frozenset[tuple[str, str]]
    write_rpcs: frozenset[tuple[str, str]] = frozenset()
    approvable_tools: frozenset[str] = frozenset()

    def __post_init__(self) -> None:
        for name in sorted({function for _, function in self.write_rpcs} | self.approvable_tools):
            if forbidden_verbs(name):
                raise ValueError(f"'{name}' may not be a write or a tool: {sorted(forbidden_verbs(name))} is not something this service does.")
        if self.read_rpcs & self.write_rpcs:
            raise ValueError("A function is listed as both a read and a write.")

    def check_rpc(self, schema: str, function: str, *, approved_write: bool) -> None:
        """Raises unless this call is allowed right now. Called before any request is built."""
        call = (schema, function)
        if call in self.read_rpcs:
            return
        if call in self.write_rpcs:
            if approved_write:
                return
            raise GuardrailViolation(f"write_without_approval:{schema}.{function}")
        raise GuardrailViolation(f"rpc_not_allowed:{schema}.{function}")

    def check_pending_tool(self, tool: str) -> None:
        """Raises unless a person may be asked to approve this tool's action."""
        if tool not in self.approvable_tools:
            raise GuardrailViolation(f"tool_not_approvable:{untrusted_text(tool, 40)}")


# The identity read and the privilege check, and nothing else. No write, no approvable tool.
DEFAULT_POLICY = Policy(
    read_rpcs=frozenset(
        {
            ("admin", "fn_current_identity_and_access"),
            ("admin", "fn_has_interface_privilege_in_org"),
        }
    )
)


def check_agent_ids(agent_ids: Any) -> None:
    """An agent is named for what it produces, never for an act this service must not perform."""
    for agent_id in agent_ids:
        if forbidden_verbs(agent_id):
            raise ValueError(f"Agent id '{agent_id}' names an act this service does not perform: {sorted(forbidden_verbs(agent_id))}.")


# ── The model call itself ────────────────────────────────────────────────────────────────


class GuardedModel:
    """
    Wraps whichever model the app runs with — the real one or a test's fake — so the same
    check stands in front of both.

    ⚠️ NO FILE WITHOUT THE RULE. A call that carries a document or an image is refused
       unless its system prompt contains UNTRUSTED_DOCUMENT_RULE. A new agent that reads a
       file cannot forget the sentence: its first run fails here, before the file is sent.

    ⚠️ AND NO TOOLS, BY SHAPE. `StructuredModel.parse` has no tools parameter. The
       pipelines in this service give the model nothing to call; the only thing a model
       reply can be is one object of a fixed schema, which code then validates.
    """

    def __init__(self, inner: StructuredModel):
        self._inner = inner

    async def parse(self, *, system: str, content: list[dict[str, Any]], output_type: type[T], effort: Effort) -> ModelReply[T]:
        carries_file = any(isinstance(block, dict) and block.get("type") in ("document", "image") for block in content)
        if carries_file and UNTRUSTED_DOCUMENT_RULE not in system:
            raise GuardrailViolation("file_without_untrusted_rule")
        return await self._inner.parse(system=system, content=content, output_type=output_type, effort=effort)
