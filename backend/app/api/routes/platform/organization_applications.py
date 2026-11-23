"""
Organization applications — 2 documented endpoints.

Control which applications each organization can use.
Reference: https://druthion-one-docs.netlify.app/apis/applications

  GET    /rest/v1/organization_application              List an organization's applications
  POST   /rest/v1/rpc/fn_save_organization_application  Add or update an application

This module   the routes above; each one validates its request and calls what it documents, as the user
app/api/schemas/platform/organization_applications.py  the request models those routes validate with, and the response shapes shown in /docs

Organization applications: the routes. Control which applications each organization can use.

Every route takes the `apikey` header and the access token (core/dependencies.py).

Each route validates its request against the reference, then calls what the reference
documents for it — a database function, a table, an Edge Function or Supabase Auth — as the
signed-in user, and returns that answer unchanged (core/upstream.py). The business logic is
the SQL and the Edge Functions the app already runs; none of it is repeated here.
"""

from typing import Annotated

from fastapi import APIRouter, Depends, Query, Request, Response

from ....core.documented import documented
from ....core.dependencies import read_profile, require_access_token, require_api_key, rpc_profile
from ....core.upstream import forward
from ...schemas.platform.organization_applications import (
    ListOrganizationApplicationsRow,
    SaveOrganizationApplicationRequest,
    SaveOrganizationApplicationRow,
)

router = APIRouter(tags=["Organization applications"], dependencies=[Depends(require_api_key), Depends(require_access_token)])


@router.get(
    "/rest/v1/organization_application",
    operation_id="organization_applications_list_organization_applications",
    summary="List an organization's applications",
    response_model=list[ListOrganizationApplicationsRow],
    dependencies=[Depends(read_profile("admin"))],
    **documented("applications/list-organization-applications"),
)
async def list_organization_applications(
    request: Request,
    organization_id: Annotated[str, Query(pattern=r"^eq\.[A-Za-z0-9-]+$", description="Use eq. followed by the ID.", examples=["eq.1042"])],
    select: Annotated[str | None, Query(description="The columns to return.", examples=["*"])] = None,
) -> Response:
    """
    See which applications are available to an organization.

    Requires: Organization Applications: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/applications/list-organization-applications

    The whole query string is passed on, so the other filters, `order`, `limit` and `offset` of the
    reference's "Methods and filters" page work. Row Level Security decides what comes back.
    """
    # The logic is admin.organization_application (select): called as the signed-in user, its answer returned unchanged.
    return await forward(request, "applications/list-organization-applications", query=request.query_params.multi_items())


@router.post(
    "/rest/v1/rpc/fn_save_organization_application",
    operation_id="organization_applications_save_organization_application",
    summary="Add or update an application",
    response_model=list[SaveOrganizationApplicationRow],
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("applications/save-organization-application"),
)
async def save_organization_application(
    request: Request,
    body: SaveOrganizationApplicationRequest,
) -> Response:
    """
    Make an application available to an organization, or change its status and default setting.

    Requires: Organization Applications: Create or Update.
    Reference: https://druthion-one-docs.netlify.app/apis/applications/save-organization-application
    """
    # The logic is admin.fn_save_organization_application: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "applications/save-organization-application", body=body)
