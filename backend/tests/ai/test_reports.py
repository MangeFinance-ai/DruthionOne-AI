import json
import logging
import re
from datetime import date
from pathlib import Path
from typing import Any

import anthropic
import httpx
import pytest

from app.main import create_app
from app.ai.tools.reports import REPORTS, ReportPick, build_proposal, resolve_period

from tests.fakes import FakeModel, settings, supabase_transport, USER_TOKEN, verifier

AUTH = {"Authorization": f"Bearer {USER_TOKEN}"}
TODAY = date(2026, 11, 16)
PROPOSE = "/ai/reports/propose"
LEDGER_GATEWAY = Path(__file__).resolve().parents[3] / "src" / "features" / "mfin" / "services" / "mfin-ledger.gateway.ts"


def picks(**fields: Any) -> FakeModel:
    return FakeModel(ReportPick(**fields))


async def propose(question: str = "Show me profit for last quarter", *, model: FakeModel | None = None, transport=None, headers=AUTH, **overrides):
    model = model if model is not None else picks(report="income-statement", period="last_quarter")
    http = httpx.AsyncClient(transport=transport or supabase_transport())
    asgi = create_app(settings(**overrides), model=model, http=http, today=lambda: TODAY, jwt_verifier=verifier())
    async with asgi.router.lifespan_context(asgi):
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
            return await client.post(PROPOSE, json={"question": question}, headers=headers), model


def only(*codes: str):
    return lambda asked, privilege: privilege == "READ" and asked[0] in codes


async def test_a_range_report_is_proposed_with_dates_resolved_by_code() -> None:
    response, model = await propose()
    assert response.status_code == 200
    assert response.json() == {
        "status": "proposed",
        "report": {"reportKey": "income-statement", "title": "Income Statement", "interfaceCode": "MFIN_RPT_IS"},
        "filters": {"dateFrom": "2026-07-01", "dateTo": "2026-09-30"},
        "explanation": "Income Statement for 1 Jul 2026 to 30 Sep 2026 (last calendar quarter).",
        "notes": [],
    }
    assert model.calls[0]["effort"] == "low"


async def test_a_point_in_time_report_takes_the_end_of_the_period_or_today() -> None:
    response, _ = await propose(model=picks(report="balance-sheet", period="last_month"))
    assert response.json()["filters"] == {"asOf": "2026-10-31"}
    assert response.json()["explanation"] == "Balance Sheet as of 31 Oct 2026 (last month)."

    response, _ = await propose(model=picks(report="ar-aging"))
    assert response.json()["filters"] == {"asOf": "2026-11-16"}
    assert response.json()["notes"] == ["The request doesn't name a date, so today is used."]


async def test_dates_the_request_states_are_used_only_when_they_are_real_and_in_order() -> None:
    response, _ = await propose(model=picks(report="project-margin", period="explicit", date_from="2026-04-01", date_to="2026-06-30"))
    assert response.json()["filters"] == {"dateFrom": "2026-04-01", "dateTo": "2026-06-30"}

    response, _ = await propose(model=picks(report="trial-balance", period="explicit", date_to="2026-03-31"))
    assert response.json()["filters"] == {"asOf": "2026-03-31"}

    for bad in ({"date_from": "2026-06-30", "date_to": "2026-04-01"}, {"date_from": "April", "date_to": "2026-02-30"}):
        response, _ = await propose(model=picks(report="income-statement", period="explicit", **bad))
        assert response.json()["filters"] == {"dateFrom": None, "dateTo": None}
        assert response.json()["notes"]


async def test_a_range_report_with_no_period_asks_the_person_to_choose_the_dates() -> None:
    response, _ = await propose(model=picks(report="income-statement"))
    body = response.json()
    assert body["filters"] == {"dateFrom": None, "dateTo": None} and body["explanation"] == "Income Statement."
    assert body["notes"] == ["The request doesn't say which dates the report should cover. Choose them before you run it."]


async def test_the_model_is_shown_only_the_reports_the_caller_can_open_and_no_ledger_data() -> None:
    seen: list[httpx.Request] = []
    transport = supabase_transport(privileges=only("MFIN_RPT_IS", "MFIN_RPT_AR"), seen=seen)
    _, model = await propose(transport=transport)
    sent = model.calls[0]["content"][0]["text"]
    assert "income-statement" in sent and "ar-aging" in sent
    assert "balance-sheet" not in sent and "trial-balance" not in sent
    assert sent.endswith("Show me profit for last quarter")
    # Identity and six privilege checks; no report was run and no table was read.
    assert all(r.url.path in ("/auth/v1/user", "/rest/v1/rpc/fn_current_identity_and_access", "/rest/v1/rpc/fn_has_interface_privilege_in_org") for r in seen)
    assert sum(r.url.path.endswith("fn_has_interface_privilege_in_org") for r in seen) == len(REPORTS)


async def test_a_pick_the_caller_cannot_open_is_no_match_whatever_the_model_says() -> None:
    response, _ = await propose(model=picks(report="balance-sheet", period="today"), transport=supabase_transport(privileges=only("MFIN_RPT_AR")))
    assert response.status_code == 200
    assert response.json() == {
        "status": "no_match",
        "explanation": "None of the reports you can open answers that. You can open: AR Aging.",
        "notes": [],
    }


async def test_no_pick_or_a_refusal_is_no_match() -> None:
    for model in (picks(), FakeModel(None, refused=True)):
        response, _ = await propose(model=model)
        assert response.json()["status"] == "no_match"


async def test_a_caller_who_can_open_no_report_is_refused_before_the_model() -> None:
    response, model = await propose(transport=supabase_transport(privileges=lambda c, p: False))
    assert response.status_code == 403 and response.json()["error"]["hint"] == "MFIN-8001"
    assert model.calls == []


async def test_access_limits_and_validation() -> None:
    response, model = await propose(headers={})
    assert response.json()["error"]["hint"] == "ROOT-1001"
    response, _ = await propose(AI_RATE_LIMIT_PER_MINUTE="0")
    assert response.status_code == 429 and response.json()["error"]["hint"] == "MFIN-8002"
    for question in ("   ", "x" * 501):
        response, model = await propose(question)
        assert response.status_code == 422 and model.calls == []


async def test_the_audit_line_names_the_report_and_never_the_question(caplog: pytest.LogCaptureFixture) -> None:
    logger = logging.getLogger("ai_service.audit")
    logger.addHandler(caplog.handler)
    try:
        await propose("How much did Red Bull make us last quarter?")
    finally:
        logger.removeHandler(caplog.handler)
    (line,) = [json.loads(r.getMessage()) for r in caplog.records if r.name == "ai_service.audit"]
    assert (line["event"], line["proposed"], line["offered"], line["outcome"]) == ("ai_report_propose", "income-statement", 6, "complete")
    assert "Red Bull" not in json.dumps(line)


# ── periods: the only place a relative period becomes a date ─────────────────────────────


@pytest.mark.parametrize(
    ("period", "today", "start", "end"),
    [
        ("today", date(2026, 11, 16), date(2026, 11, 16), date(2026, 11, 16)),
        ("this_month", date(2026, 11, 16), date(2026, 11, 1), date(2026, 11, 16)),
        ("last_month", date(2026, 3, 31), date(2026, 2, 1), date(2026, 2, 28)),
        ("last_month", date(2026, 1, 15), date(2025, 12, 1), date(2025, 12, 31)),
        ("this_quarter", date(2026, 11, 16), date(2026, 10, 1), date(2026, 11, 16)),
        ("last_quarter", date(2026, 11, 16), date(2026, 7, 1), date(2026, 9, 30)),
        ("last_quarter", date(2026, 2, 10), date(2025, 10, 1), date(2025, 12, 31)),
        ("this_year", date(2026, 11, 16), date(2026, 1, 1), date(2026, 11, 16)),
        ("last_year", date(2024, 2, 29), date(2023, 1, 1), date(2023, 12, 31)),
    ],
)
def test_named_periods_are_calendar_periods(period: str, today: date, start: date, end: date) -> None:
    assert resolve_period(period, today)[:2] == (start, end)


def test_a_pick_outside_the_offered_list_is_never_proposed() -> None:
    offered = [r for r in REPORTS if r.key == "ap-aging"]
    assert build_proposal(ReportPick(report="trial-balance"), offered, TODAY)["status"] == "no_match"
    assert build_proposal(None, offered, TODAY)["status"] == "no_match"


# ── parity with the app ──────────────────────────────────────────────────────────────────


def test_every_report_names_the_interface_the_reports_screen_checks() -> None:
    """
    ⚠️ TWO LISTS, ONE ANSWER — the same reason as test_registry_parity.py. The Reports
       screen gates each report on REPORT_INTERFACE; a different code here would propose a
       report the person cannot open, or hide one they can.
    """
    source = LEDGER_GATEWAY.read_text(encoding="utf-8")
    block = re.search(r"REPORT_INTERFACE[^=]*=\s*Object\.freeze\(\{(.*?)\}\)", source, flags=re.S)
    assert block, "REPORT_INTERFACE not found in mfin-ledger.gateway.ts"
    frontend = dict(re.findall(r"'([a-z-]+)':\s*'([A-Z_]+)'", block.group(1)))
    assert {r.key: r.interface_code for r in REPORTS} == frontend


def test_the_pick_schema_is_accepted_by_the_structured_output_transform() -> None:
    schema = anthropic.transform_schema(ReportPick.model_json_schema())
    assert schema["type"] == "object" and schema.get("additionalProperties") is False
