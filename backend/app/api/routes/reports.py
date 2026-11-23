"""
POST /ai/reports/propose: which standard report, with which dates (ai/tools/reports.py). The app runs the report.
"""

from typing import Any

from fastapi import APIRouter, Header, Request

from ...ai.tools.reports import propose_report
from ..schemas.ai import ReportProposeRequest
from .ai_context import AiRouteContext


def register(router: APIRouter, ctx: AiRouteContext) -> None:
    gateway, run_context, today = ctx.gateway, ctx.run_context, ctx.today

    @router.post("/ai/reports/propose")
    async def reports_propose(body: ReportProposeRequest, request: Request, authorization: str | None = Header(default=None)):
        audit: dict[str, Any] = {}

        async def handle() -> dict[str, Any]:
            session = await gateway.open_session(request, gateway.require_token(authorization), audit)
            return await propose_report(run_context(session, request, audit), body.question, today)

        return await gateway.respond("ai_report_propose", audit, handle)
