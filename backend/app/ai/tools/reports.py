"""
POST /ai/reports/propose: turn a plain-language request into one of MFIN's six standard
reports and the filters to run it with. The service proposes; the app runs the report
through its own screen and fn_mfin_run_report, with the person's own grant.

No report is run here and no figure is read. The model sees the request and the titles of
the reports this person may open — nothing from the ledger — and its whole output is a
report key and a period name, both validated against the lists below.
"""

from collections.abc import Callable
from dataclasses import dataclass
from datetime import date, timedelta
from typing import Any, Literal

from pydantic import BaseModel, Field

from ..agents.catalog import RunContext
from ...core.registry_errors import NOT_AVAILABLE, AgentError
from ..security.rbac import Requirement, held
from .remittance import parse_iso_date
from ..prompts.agent_prompts import REPORT_PROPOSE_SYSTEM as PROPOSE_SYSTEM

ReportKey = Literal["trial-balance", "balance-sheet", "income-statement", "ar-aging", "ap-aging", "project-margin"]
Period = Literal["today", "this_month", "last_month", "this_quarter", "last_quarter", "this_year", "last_year", "explicit"]


@dataclass(frozen=True)
class ReportSpec:
    """
    One report the Reports screen offers. `key` and `interface_code` mirror REPORT_INTERFACE
    in src/features/mfin/services/mfin-ledger.gateway.ts (tests/ai/test_reports.py reads that
    file and fails if they drift); `filter` mirrors the descriptor in ReportScreen.tsx.

    ⚠️ `answers` DESCRIBES THE QUESTION, NEVER THE COMPUTATION — the same rule
       ReportScreen.tsx sets for its descriptors. No account ranges, no sign conventions,
       no bucket definitions: how a report is computed lives in the database only.
    """

    key: str
    title: str
    interface_code: str
    filter: Literal["asOf", "dateRange"]
    answers: str

    @property
    def requirement(self) -> Requirement:
        return Requirement((self.interface_code,), "READ")


REPORTS: tuple[ReportSpec, ...] = (
    ReportSpec("trial-balance", "Trial Balance", "MFIN_RPT_TB", "asOf", "every ledger account's balance at a date"),
    ReportSpec("balance-sheet", "Balance Sheet", "MFIN_RPT_BS", "asOf", "assets, liabilities and equity at a date"),
    ReportSpec("income-statement", "Income Statement", "MFIN_RPT_IS", "dateRange", "revenue, expenses and profit over a period"),
    ReportSpec("ar-aging", "AR Aging", "MFIN_RPT_AR", "asOf", "what customers owe, by how overdue it is"),
    ReportSpec("ap-aging", "AP Aging", "MFIN_RPT_AP", "asOf", "what is owed to vendors, by how overdue it is"),
    ReportSpec("project-margin", "Project Margin", "MFIN_RPT_MARGIN", "dateRange", "revenue, cost and margin by project over a period"),
)


class ReportPick(BaseModel):
    report: ReportKey | None = Field(default=None, description="A key from the list given, or null.")
    period: Period | None = None
    date_from: str | None = Field(default=None, description="YYYY-MM-DD; only with period 'explicit'.")
    date_to: str | None = Field(default=None, description="YYYY-MM-DD; only with period 'explicit'.")


def propose_request(question: str, offered: list[ReportSpec]) -> str:
    listing = "\n".join(f"- {r.key}: {r.title}, {r.answers}" for r in offered)
    return f"Reports this person can open:\n{listing}\n\nTheir request:\n{question}"


def _quarter_start(day: date) -> date:
    return date(day.year, 3 * ((day.month - 1) // 3) + 1, 1)


def resolve_period(period: str, today: date) -> tuple[date, date, str]:
    """
    A named period as real dates. This is the only place a relative period becomes a date
    (rule 2: the model never computes one).

    ⚠️ CALENDAR PERIODS, AND "THIS ..." STOPS TODAY. A quarter here is Jan–Mar, Apr–Jun and
       so on, and a year starts on 1 January, whatever the organization's fiscal calendar
       is — which is why the label says "calendar" and the dates are shown to the person
       before anything runs.
    """
    if period == "today":
        return today, today, "today"
    if period == "this_month":
        return today.replace(day=1), today, "this month to date"
    if period == "last_month":
        end = today.replace(day=1) - timedelta(days=1)
        return end.replace(day=1), end, "last month"
    if period == "this_quarter":
        return _quarter_start(today), today, "this calendar quarter to date"
    if period == "last_quarter":
        end = _quarter_start(today) - timedelta(days=1)
        return _quarter_start(end), end, "last calendar quarter"
    if period == "this_year":
        return date(today.year, 1, 1), today, "this calendar year to date"
    if period == "last_year":
        return date(today.year - 1, 1, 1), date(today.year - 1, 12, 31), "last calendar year"
    raise ValueError(period)


def _shown(day: date) -> str:
    return f"{day.day} {day:%b %Y}"


def no_match(offered: list[ReportSpec]) -> dict[str, Any]:
    titles = ", ".join(r.title for r in offered)
    return {
        "status": "no_match",
        "explanation": f"None of the reports you can open answers that. You can open: {titles}.",
        "notes": [],
    }


def build_proposal(pick: ReportPick | None, offered: list[ReportSpec], today: date) -> dict[str, Any]:
    """
    The model's pick, checked and turned into filters. `offered` is what the caller's own
    grants allow; a pick outside it — whatever the model was told — is no match.
    """
    spec = next((r for r in offered if pick is not None and r.key == pick.report), None)
    if pick is None or spec is None:
        return no_match(offered)

    start: date | None = None
    end: date | None = None
    label: str | None = None
    notes: list[str] = []
    if pick.period == "explicit":
        start, end = parse_iso_date(pick.date_from), parse_iso_date(pick.date_to)
        if start and end and start > end:
            start = end = None
            notes.append("The dates in the request are out of order, so none were filled in.")
    elif pick.period is not None:
        start, end, label = resolve_period(pick.period, today)
    suffix = f" ({label})" if label else ""

    if spec.filter == "asOf":
        as_of = end or start
        if as_of is None:
            as_of = today
            notes.append("The request doesn't name a date, so today is used.")
        filters: dict[str, str | None] = {"asOf": as_of.isoformat()}
        explanation = f"{spec.title} as of {_shown(as_of)}{suffix}."
    else:
        filters = {"dateFrom": start.isoformat() if start else None, "dateTo": end.isoformat() if end else None}
        if start and end:
            explanation = f"{spec.title} for {_shown(start)} to {_shown(end)}{suffix}."
        else:
            explanation = f"{spec.title}."
            notes.append("The request doesn't say which dates the report should cover. Choose them before you run it.")

    return {
        "status": "proposed",
        "report": {"reportKey": spec.key, "title": spec.title, "interfaceCode": spec.interface_code},
        # The keys fn_mfin_run_report reads. No bookCode: the person chooses the book on the screen.
        "filters": filters,
        "explanation": explanation,
        "notes": notes,
    }


async def propose_report(ctx: RunContext, question: str, today: Callable[[], date]) -> dict[str, Any]:
    granted = await held(ctx.sb, ctx.caller.organization_id, [r.requirement for r in REPORTS])
    offered = [r for r in REPORTS if r.requirement in granted]
    ctx.audit["offered"] = len(offered)
    if not offered:
        # Before the model call: someone who can open no report has nothing to be proposed.
        raise AgentError(NOT_AVAILABLE, "no_report_readable")

    reply = await ctx.model.parse(
        system=PROPOSE_SYSTEM,
        content=[{"type": "text", "text": propose_request(question, offered)}],
        output_type=ReportPick,
        effort=ctx.settings.propose_effort,
    )
    ctx.audit.update(input_tokens=reply.input_tokens, output_tokens=reply.output_tokens, refused=reply.refused)
    proposal = build_proposal(reply.parsed, offered, today())
    ctx.audit["proposed"] = proposal["report"]["reportKey"] if proposal["status"] == "proposed" else None
    return proposal
