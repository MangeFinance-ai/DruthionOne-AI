import json

import anthropic
import httpx2  # the SDK's own HTTP client since anthropic 2.4; it rejects plain httpx objects

from app.ai.tools.drafting import DraftOut
from app.models.llm import ClaudeModel

from tests.fakes import settings


def anthropic_client(seen: list[dict], *, stop_reason: str = "end_turn", text: str | None = None) -> anthropic.AsyncAnthropic:
    def handler(request: httpx2.Request) -> httpx2.Response:
        seen.append(json.loads(request.content))
        return httpx2.Response(
            200,
            json={
                "id": "msg_1", "type": "message", "role": "assistant", "model": "claude-opus-5-5",
                "content": [{"type": "text", "text": text if text is not None else json.dumps({"subject": "s", "body": "b"})}],
                "stop_reason": stop_reason, "stop_sequence": None,
                "usage": {"input_tokens": 11, "output_tokens": 7},
            },
        )

    return anthropic.AsyncAnthropic(api_key="test", http_client=httpx2.AsyncClient(transport=httpx2.MockTransport(handler)), max_retries=0)


async def test_the_request_sets_model_effort_and_a_json_schema_and_no_thinking() -> None:
    seen: list[dict] = []
    model = ClaudeModel(settings(), anthropic_client(seen))
    reply = await model.parse(system="sys", content=[{"type": "text", "text": "hi"}], output_type=DraftOut, effort="low")

    request = seen[0]
    assert request["model"] == "claude-opus-5-5"
    assert request["output_config"]["effort"] == "low"
    assert request["output_config"]["format"]["type"] == "json_schema"
    assert "thinking" not in request  # Opus 5.5: always adaptive, effort is the only control
    assert reply.parsed == DraftOut(subject="s", body="b")
    assert (reply.input_tokens, reply.output_tokens) == (11, 7)


async def test_both_output_schemas_are_accepted_by_the_structured_output_transform() -> None:
    from app.ai.tools.remittance import RemittanceOut

    for output_type in (DraftOut, RemittanceOut):
        schema = anthropic.transform_schema(output_type.model_json_schema())
        assert schema["type"] == "object" and schema.get("additionalProperties") is False


async def test_claude_settings_ignore_bare_claude_variables(monkeypatch) -> None:
    monkeypatch.setenv("CLAUDE_EFFORT", "high")  # what Claude Code exports into child processes
    assert settings().draft_effort == "low"


async def test_a_refusal_is_no_answer_not_an_error_and_keeps_its_token_count() -> None:
    seen: list[dict] = []
    model = ClaudeModel(settings(), anthropic_client(seen, stop_reason="refusal", text=""))
    reply = await model.parse(system="sys", content=[{"type": "text", "text": "hi"}], output_type=DraftOut, effort="low")
    assert reply.parsed is None and reply.refused is True
    assert reply.input_tokens == 11


async def test_output_that_does_not_fit_the_schema_is_no_answer() -> None:
    seen: list[dict] = []
    model = ClaudeModel(settings(), anthropic_client(seen, text='{"subject": "only half"}'))
    reply = await model.parse(system="sys", content=[{"type": "text", "text": "hi"}], output_type=DraftOut, effort="low")
    assert reply.parsed is None and reply.refused is False


async def test_running_out_of_tokens_is_the_run_limit() -> None:
    import pytest

    from app.core.registry_errors import AgentError

    model = ClaudeModel(settings(), anthropic_client([], stop_reason="max_tokens", text='{"subj'))
    with pytest.raises(AgentError) as limit:
        await model.parse(system="sys", content=[{"type": "text", "text": "hi"}], output_type=DraftOut, effort="low")
    assert limit.value.error.code == "MFIN-8003"
