from dataclasses import dataclass
from typing import Any, Generic, Protocol, TypeVar

import anthropic
from pydantic import BaseModel, ValidationError

from ..core.config import Effort, Settings
from ..core.registry_errors import RATE_LIMITED, RUN_LIMIT, SYSTEM, AgentError

T = TypeVar("T", bound=BaseModel)


@dataclass(frozen=True)
class ModelReply(Generic[T]):
    """
    What one model call produced. `parsed` is None when the model refused or its output did
    not fit the schema — callers treat that as "no usable answer", never as an empty one.
    """

    parsed: T | None
    refused: bool
    input_tokens: int
    output_tokens: int


class StructuredModel(Protocol):
    async def parse(
        self, *, system: str, content: list[dict[str, Any]], output_type: type[T], effort: Effort
    ) -> ModelReply[T]: ...


class ClaudeModel:
    """
    One Claude call with structured output. Every agent in this service is a fixed
    pipeline — code reads, the model writes or transcribes one thing, code decides — so
    there is no tool loop here (the AI architecture guide's rule: "the model reads, code
    decides"). When a tool-using agent arrives (S02 chat), it gets its own module.

    ⚠️ NO `thinking` PARAMETER. Opus 5.5 always thinks adaptively; `effort` is the only
       control and is set per task from Settings so it can't drift with a model change.

    ⚠️ `messages.create`, NOT `messages.parse`. `parse` validates the text before the
       caller can look at `stop_reason`, so a refusal (empty text) surfaced as a parse
       error — indistinguishable from a malformed answer, and with its token usage lost.
       Here the stop reason is checked first and the schema is validated afterwards.
    """

    def __init__(self, settings: Settings, client: anthropic.AsyncAnthropic | None = None):
        self._settings = settings
        self._client = client or anthropic.AsyncAnthropic(max_retries=2, timeout=120.0)

    async def parse(
        self, *, system: str, content: list[dict[str, Any]], output_type: type[T], effort: Effort
    ) -> ModelReply[T]:
        schema = anthropic.transform_schema(output_type.model_json_schema())
        try:
            response = await self._client.messages.create(
                model=self._settings.claude_model,
                max_tokens=self._settings.claude_max_tokens,
                system=system,
                messages=[{"role": "user", "content": content}],
                output_config={"effort": effort, "format": {"type": "json_schema", "schema": schema}},
            )
        except anthropic.RateLimitError as exc:
            raise AgentError(RATE_LIMITED, "provider_rate_limited") from exc
        except (anthropic.APIConnectionError, anthropic.APIStatusError) as exc:
            raise AgentError(SYSTEM, f"provider_error:{type(exc).__name__}") from exc

        usage = response.usage
        tokens = {"input_tokens": usage.input_tokens or 0, "output_tokens": usage.output_tokens or 0}
        if response.stop_reason == "refusal":
            return ModelReply(parsed=None, refused=True, **tokens)
        if response.stop_reason == "max_tokens":
            raise AgentError(RUN_LIMIT, "max_tokens")
        text = "".join(block.text for block in response.content if block.type == "text")
        try:
            parsed = output_type.model_validate_json(text)
        except ValidationError:
            return ModelReply(parsed=None, refused=False, **tokens)
        return ModelReply(parsed=parsed, refused=False, **tokens)
