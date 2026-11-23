"""
Organizations — 13 documented endpoints.

Create organizations and child organizations, then update, reorder, deactivate or remove them.
Reference: https://druthion-one-docs.netlify.app/apis/organizations

  POST   /rest/v1/rpc/fn_authorized_organizations        List my organizations
  GET    /rest/v1/organization                           Get one organization
  POST   /functions/v1/onboard-organization              Create an organization with its administrator
  POST   /rest/v1/rpc/fn_create_descendant_organization  Create a child organization
  POST   /rest/v1/rpc/fn_provision_organization          Create an organization and add applications
  POST   /rest/v1/rpc/fn_provider_create_organization    Create a top-level organization
  PATCH  /rest/v1/organization                           Update an organization
  POST   /rest/v1/rpc/fn_move_organization_sibling       Reorder an organization
  POST   /rest/v1/rpc/fn_organization_status_impact      Preview a status change
  POST   /rest/v1/rpc/fn_set_organization_status         Activate or deactivate an organization
  POST   /rest/v1/rpc/fn_preview_organization_deletion   Preview a deletion
  POST   /functions/v1/delete-organization               Permanently delete an organization
  DELETE /rest/v1/organization                           Delete an empty organization

This module   the routes above; each one validates its request and calls what it documents, as the user
app/api/schemas/platform/organizations.py  the request models those routes validate with, and the response shapes shown in /docs

Organizations: the routes. Create organizations and child organizations, then update, reorder, deactivate or remove them.

Every route takes the `apikey` header and the access token (core/dependencies.py).

Each route validates its request against the reference, then calls what the reference
documents for it — a database function, a table, an Edge Function or Supabase Auth — as the
signed-in user, and returns that answer unchanged (core/upstream.py). The business logic is
the SQL and the Edge Functions the app already runs; none of it is repeated here.
"""

from typing import Annotated

from fastapi import APIRouter, Depends, Header, Query, Request, Response

from ....core.documented import documented
from ....core.dependencies import read_profile, require_access_token, require_api_key, rpc_profile, write_profile
from ....core.upstream import forward
from ...schemas.platform.organizations import (
    CreateAndEntitleOrganizationRequest,
    CreateAndEntitleOrganizationResponse,
    CreateChildOrganizationRequest,
    CreateChildOrganizationResponse,
    CreateOrganizationRequest,
    CreateOrganizationResponse,
    CreateTopLevelOrganizationRequest,
    CreateTopLevelOrganizationResponse,
    DeleteOrganizationPermanentlyRequest,
    DeleteOrganizationPermanentlyResponse,
    GetOrganizationRow,
    ListOrganizationsRow,
    OrganizationStatusImpactRequest,
    OrganizationStatusImpactResponse,
    PreviewOrganizationDeletionRequest,
    PreviewOrganizationDeletionResponse,
    ReorderOrganizationRequest,
    ReorderOrganizationResponse,
    SetOrganizationStatusRequest,
    SetOrganizationStatusResponse,
    UpdateOrganizationRequest,
    UpdateOrganizationRow,
)

router = APIRouter(tags=["Organizations"], dependencies=[Depends(require_api_key), Depends(require_access_token)])


@router.post(
    "/rest/v1/rpc/fn_authorized_organizations",
    operation_id="organizations_list_organizations",
    summary="List my organizations",
    response_model=list[ListOrganizationsRow],
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("organizations/list-organizations"),
)
async def list_organizations(
    request: Request,
) -> Response:
    """
    List every organization you are allowed to see, with its parent organization and level.

    Requires: Organizations: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/organizations/list-organizations
    """
    # The logic is admin.fn_authorized_organizations: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/list-organizations")


@router.get(
    "/rest/v1/organization",
    operation_id="organizations_get_organization",
    summary="Get one organization",
    response_model=list[GetOrganizationRow],
    dependencies=[Depends(read_profile("admin"))],
    **documented("organizations/get-organization"),
)
async def get_organization(
    request: Request,
    organization_id: Annotated[str, Query(pattern=r"^eq\.[A-Za-z0-9-]+$", description="Use eq. followed by the ID.", examples=["eq.1042"])],
    select: Annotated[str | None, Query(description="The columns to return.", examples=["organization_id,organization_code,organization_name,status,parent_organization_id"])] = None,
) -> Response:
    """
    Read a single organization by its ID.

    Requires: Organizations: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/organizations/get-organization

    The whole query string is passed on, so the other filters, `order`, `limit` and `offset` of the
    reference's "Methods and filters" page work. Row Level Security decides what comes back.
    """
    # The logic is admin.organization (select): called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/get-organization", query=request.query_params.multi_items())


@router.post(
    "/functions/v1/onboard-organization",
    operation_id="organizations_create_organization",
    summary="Create an organization with its administrator",
    response_model=CreateOrganizationResponse,
    **documented("organizations/create-organization"),
)
async def create_organization(
    request: Request,
    body: CreateOrganizationRequest,
) -> Response:
    """
    The complete setup in one call: creates the organization, its first administrator and its applications. If it fails, nothing is saved, and it is safe to send again.

    Requires: Organizations: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/organizations/create-organization
    """
    # The logic is Edge Function onboard-organization: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/create-organization", body=body)


@router.post(
    "/rest/v1/rpc/fn_create_descendant_organization",
    operation_id="organizations_create_child_organization",
    summary="Create a child organization",
    response_model=CreateChildOrganizationResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("organizations/create-child-organization"),
)
async def create_child_organization(
    request: Request,
    body: CreateChildOrganizationRequest,
) -> Response:
    """
    Add an organization under one you administer. This creates the organization only, with no administrator or applications.

    Requires: Organizations: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/organizations/create-child-organization
    """
    # The logic is admin.fn_create_descendant_organization: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/create-child-organization", body=body)


@router.post(
    "/rest/v1/rpc/fn_provision_organization",
    operation_id="organizations_create_and_entitle_organization",
    summary="Create an organization and add applications",
    response_model=CreateAndEntitleOrganizationResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("organizations/create-and-entitle-organization"),
)
async def create_and_entitle_organization(
    request: Request,
    body: CreateAndEntitleOrganizationRequest,
) -> Response:
    """
    Create an organization and make applications available in one step.

    Requires: Organizations: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/organizations/create-and-entitle-organization
    """
    # The logic is admin.fn_provision_organization: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/create-and-entitle-organization", body=body)


@router.post(
    "/rest/v1/rpc/fn_provider_create_organization",
    operation_id="organizations_create_top_level_organization",
    summary="Create a top-level organization",
    response_model=CreateTopLevelOrganizationResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("organizations/create-top-level-organization"),
)
async def create_top_level_organization(
    request: Request,
    body: CreateTopLevelOrganizationRequest,
) -> Response:
    """
    For platform administrators only: add a new top-level company.

    Requires: Platform administrator.
    Reference: https://druthion-one-docs.netlify.app/apis/organizations/create-top-level-organization
    """
    # The logic is admin.fn_provider_create_organization: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/create-top-level-organization", body=body)


@router.patch(
    "/rest/v1/organization",
    operation_id="organizations_update_organization",
    summary="Update an organization",
    response_model=list[UpdateOrganizationRow],
    dependencies=[Depends(write_profile("admin"))],
    **documented("organizations/update-organization"),
)
async def update_organization(
    request: Request,
    body: UpdateOrganizationRequest,
    organization_id: Annotated[str, Query(pattern=r"^eq\.[A-Za-z0-9-]+$", description="Use eq. followed by the ID.", examples=["eq.1042"])],
    prefer: Annotated[str | None, Header(alias="Prefer", description="Returns the saved record in the response. Use return=representation.")] = None,
) -> Response:
    """
    Change an organization's name, location, time zone or currency. Send only the fields you are changing.

    Requires: Organizations: Update.
    Reference: https://druthion-one-docs.netlify.app/apis/organizations/update-organization

    Only the documented filter is passed on: a change or a removal addresses the one record it names.
    """
    # The logic is admin.organization (update): called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/update-organization", body=body, query=[("organization_id", organization_id)])


@router.post(
    "/rest/v1/rpc/fn_move_organization_sibling",
    operation_id="organizations_reorder_organization",
    summary="Reorder an organization",
    response_model=ReorderOrganizationResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("organizations/reorder-organization"),
)
async def reorder_organization(
    request: Request,
    body: ReorderOrganizationRequest,
) -> Response:
    """
    Move an organization up or down among those that share its parent organization.

    Requires: Organizations: Update.
    Reference: https://druthion-one-docs.netlify.app/apis/organizations/reorder-organization
    """
    # The logic is admin.fn_move_organization_sibling: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/reorder-organization", body=body)


@router.post(
    "/rest/v1/rpc/fn_organization_status_impact",
    operation_id="organizations_organization_status_impact",
    summary="Preview a status change",
    response_model=OrganizationStatusImpactResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("organizations/organization-status-impact"),
)
async def organization_status_impact(
    request: Request,
    body: OrganizationStatusImpactRequest,
) -> Response:
    """
    See how many people and child organizations a status change would affect.

    Reference: https://druthion-one-docs.netlify.app/apis/organizations/organization-status-impact
    """
    # The logic is admin.fn_organization_status_impact: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/organization-status-impact", body=body)


@router.post(
    "/rest/v1/rpc/fn_set_organization_status",
    operation_id="organizations_set_organization_status",
    summary="Activate or deactivate an organization",
    response_model=SetOrganizationStatusResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("organizations/set-organization-status"),
)
async def set_organization_status(
    request: Request,
    body: SetOrganizationStatusRequest,
) -> Response:
    """
    Turn an organization on or off. An inactive organization also stops its child organizations.

    Requires: Organizations: Update.
    Reference: https://druthion-one-docs.netlify.app/apis/organizations/set-organization-status
    """
    # The logic is admin.fn_set_organization_status: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/set-organization-status", body=body)


@router.post(
    "/rest/v1/rpc/fn_preview_organization_deletion",
    operation_id="organizations_preview_organization_deletion",
    summary="Preview a deletion",
    response_model=PreviewOrganizationDeletionResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("organizations/preview-organization-deletion"),
)
async def preview_organization_deletion(
    request: Request,
    body: PreviewOrganizationDeletionRequest,
) -> Response:
    """
    See exactly what a permanent deletion would remove before you confirm it.

    Reference: https://druthion-one-docs.netlify.app/apis/organizations/preview-organization-deletion
    """
    # The logic is admin.fn_preview_organization_deletion: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/preview-organization-deletion", body=body)


@router.post(
    "/functions/v1/delete-organization",
    operation_id="organizations_delete_organization_permanently",
    summary="Permanently delete an organization",
    response_model=DeleteOrganizationPermanentlyResponse,
    **documented("organizations/delete-organization-permanently"),
)
async def delete_organization_permanently(
    request: Request,
    body: DeleteOrganizationPermanentlyRequest,
) -> Response:
    """
    Permanently removes an organization, its child organizations and their data. This cannot be undone.

    Reference: https://druthion-one-docs.netlify.app/apis/organizations/delete-organization-permanently
    """
    # The logic is Edge Function delete-organization: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/delete-organization-permanently", body=body)


@router.delete(
    "/rest/v1/organization",
    operation_id="organizations_delete_organization",
    summary="Delete an empty organization",
    response_model=None,
    dependencies=[Depends(write_profile("admin"))],
    **documented("organizations/delete-organization"),
)
async def delete_organization(
    request: Request,
    organization_id: Annotated[str, Query(pattern=r"^eq\.[A-Za-z0-9-]+$", description="Use eq. followed by the ID.", examples=["eq.1042"])],
) -> Response:
    """
    Remove an organization that has no child organizations.

    Requires: Organizations: Delete.
    Reference: https://druthion-one-docs.netlify.app/apis/organizations/delete-organization

    Only the documented filter is passed on: a change or a removal addresses the one record it names.
    """
    # The logic is admin.organization (delete): called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/delete-organization", query=[("organization_id", organization_id)])
