"""
Session and context — 3 documented endpoints.

See who you are and choose the organization and application you are working in.
Reference: https://druthion-one-docs.netlify.app/apis/session

  POST   /rest/v1/rpc/fn_current_identity_and_access  Get my identity and access
  POST   /rest/v1/rpc/fn_switch_organization          Switch active organization
  POST   /rest/v1/rpc/fn_switch_application           Switch active application

This module   the routes above; each one validates its request and calls what it documents, as the user
app/api/schemas/platform/session.py  the request models those routes validate with, and the response shapes shown in /docs

Session and context: the routes. See who you are and choose the organization and application you are working in.

Every route takes the `apikey` header and the access token (core/dependencies.py).

Each route validates its request against the reference, then calls what the reference
documents for it — a database function, a table, an Edge Function or Supabase Auth — as the
signed-in user, and returns that answer unchanged (core/upstream.py). The business logic is
the SQL and the Edge Functions the app already runs; none of it is repeated here.
"""

from fastapi import APIRouter, Depends, Request, Response

from ....core.documented import documented
from ....core.dependencies import require_access_token, require_api_key, rpc_profile
from ....core.upstream import forward
from ...schemas.platform.session import (
    CurrentAccessRequest,
    CurrentAccessResponse,
    SwitchApplicationRequest,
    SwitchOrganizationRequest,
)

router = APIRouter(tags=["Session and context"], dependencies=[Depends(require_api_key), Depends(require_access_token)])


@router.post(
    "/rest/v1/rpc/fn_current_identity_and_access",
    operation_id="session_current_access",
    summary="Get my identity and access",
    response_model=CurrentAccessResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("session/current-access"),
)
async def current_access(
    request: Request,
    body: CurrentAccessRequest,
) -> Response:
    """
    See who you are, your organizations, your active organization and the applications you can open.

    Reference: https://druthion-one-docs.netlify.app/apis/session/current-access
    """
    # The logic is admin.fn_current_identity_and_access: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "session/current-access", body=body)


@router.post(
    "/rest/v1/rpc/fn_switch_organization",
    operation_id="session_switch_organization",
    summary="Switch active organization",
    response_model=None,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("session/switch-organization"),
)
async def switch_organization(
    request: Request,
    body: SwitchOrganizationRequest,
) -> Response:
    """
    Choose the organization your next calls apply to. Most calls act on your active organization.

    Reference: https://druthion-one-docs.netlify.app/apis/session/switch-organization
    """
    # The logic is admin.fn_switch_organization: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "session/switch-organization", body=body)


@router.post(
    "/rest/v1/rpc/fn_switch_application",
    operation_id="session_switch_application",
    summary="Switch active application",
    response_model=None,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("session/switch-application"),
)
async def switch_application(
    request: Request,
    body: SwitchApplicationRequest,
) -> Response:
    """
    Choose the application your next calls apply to.

    Reference: https://druthion-one-docs.netlify.app/apis/session/switch-application
    """
    # The logic is admin.fn_switch_application: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "session/switch-application", body=body)
