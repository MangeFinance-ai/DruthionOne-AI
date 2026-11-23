"""
POST /ai/import/ap-bill/extract: a supplier's bill, read into the New bill form's fields. A fixed pipeline (ai/tools/extract.py), not an agent.
"""

from typing import Any

from fastapi import APIRouter, Header, Request

from ...ai.security.rbac import has_privilege
from ...ai.tools.extract import BILL_CREATE, extract_ap_bill
from ...core.registry_errors import NOT_AVAILABLE, AgentError
from ..schemas.ai import ApBillExtractRequest
from .ai_context import AiRouteContext


def register(router: APIRouter, ctx: AiRouteContext) -> None:
    gateway, run_context = ctx.gateway, ctx.run_context

    @router.post("/ai/import/ap-bill/extract")
    async def ap_bill_extract(body: ApBillExtractRequest, request: Request, authorization: str | None = Header(default=None)):
        audit: dict[str, Any] = {}

        async def handle() -> dict[str, Any]:
            session = await gateway.open_session(request, gateway.require_token(authorization), audit)
            if not await has_privilege(session.sb, session.caller.organization_id, BILL_CREATE):
                raise AgentError(NOT_AVAILABLE, f"missing:{BILL_CREATE.interface_codes[0]}:{BILL_CREATE.privilege}")
            return await extract_ap_bill(
                run_context(session, request, audit), media_type=body.file.mediaType, data=body.file.data, consent=body.fileConsent
            )

        return await gateway.respond("ai_ap_bill_extract", audit, handle)
