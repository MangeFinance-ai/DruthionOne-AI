"""
The request bodies of every /ai/* route. Anything not declared here is rejected by
FastAPI before a route runs (INVALID_REQUEST), so these models are the whole input surface.
"""

from typing import Annotated, Literal

from pydantic import BaseModel, BeforeValidator, Field, StringConstraints

from ...ai.security.guardrails import strip_hidden

# ⚠️ BEFORE THE LENGTH RULES. Text a person pastes can carry characters they cannot see
#    (direction overrides, zero-width and "tag" characters); those are dropped first, so a
#    message that is nothing but hidden characters is an empty message and is refused.
#    In an Annotated type it is written AFTER StringConstraints: pydantic runs a before-
#    validator outermost, and written first it made "   " pass as an empty message.
Visible = BeforeValidator(lambda value: strip_hidden(value) if isinstance(value, str) else value)

UUID_PATTERN = r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"


class ContextIn(BaseModel):
    # `screenCode` and `recordLabel` are display context (aiAgent.types.ts says so); neither
    # authorizes anything. `recordRef` is the one value an agent reads, and it is validated there.
    screenCode: str = Field(max_length=64, pattern=r"^[A-Z0-9_]+$")
    recordRef: str | None = Field(default=None, max_length=64)
    recordLabel: str | None = Field(default=None, max_length=200)


class FileIn(BaseModel):
    mediaType: str = Field(max_length=64)
    data: str  # base64; size and content are checked in remittance.decode_upload


class RunRequest(BaseModel):
    context: ContextIn
    question: Annotated[str, Visible] = Field(default="", max_length=1000)
    file: FileIn | None = None
    fileConsent: bool = False


class ChatRequest(BaseModel):
    # Absent on the first turn: the service issues the id and returns it. A client may only
    # ever name a conversation of its own — see chat.thread_key.
    conversationId: str | None = Field(default=None, pattern=UUID_PATTERN)
    message: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=4000), Visible]
    context: ContextIn | None = None


class DecisionRequest(BaseModel):
    # The pending action's id, as the service returned it in `pendingAction.id`.
    actionId: str = Field(min_length=1, max_length=64, pattern=r"^[A-Za-z0-9_-]+$")
    decision: Literal["approve", "reject"]


class ApBillExtractRequest(BaseModel):
    file: FileIn
    fileConsent: bool = False


class ReportProposeRequest(BaseModel):
    question: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=500), Visible]
