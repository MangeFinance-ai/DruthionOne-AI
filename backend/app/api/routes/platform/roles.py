"""
Roles and access — 5 documented endpoints.

Define what each role can do and decide who holds it.
Reference: https://druthion-one-docs.netlify.app/apis/roles

  POST   /rest/v1/rpc/fn_role_directory          List roles
  POST   /rest/v1/rpc/fn_create_role_and_assign  Create a role
  POST   /rest/v1/rpc/fn_save_role_grants        Update what a role can do
  POST   /rest/v1/rpc/fn_assign_access           Give a role to people
  POST   /rest/v1/rpc/fn_remove_access           Remove a role from a person

This module   the routes above; each one validates its request and calls what it documents, as the user
app/api/schemas/platform/roles.py  the request models those routes validate with, and the response shapes shown in /docs

Roles and access: the routes. Define what each role can do and decide who holds it.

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
from ...schemas.platform.roles import (
    AssignAccessRequest,
    AssignAccessResponse,
    CreateRoleRequest,
    CreateRoleResponse,
    ListRolesRow,
    RemoveAccessRequest,
    RemoveAccessResponse,
    SaveRolePermissionsRequest,
    SaveRolePermissionsResponse,
)

router = APIRouter(tags=["Roles and access"], dependencies=[Depends(require_api_key), Depends(require_access_token)])


@router.post(
    "/rest/v1/rpc/fn_role_directory",
    operation_id="roles_list_roles",
    summary="List roles",
    response_model=list[ListRolesRow],
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("roles/list-roles"),
)
async def list_roles(
    request: Request,
) -> Response:
    """
    List the roles you can see, with their organization and application.

    Reference: https://druthion-one-docs.netlify.app/apis/roles/list-roles
    """
    # The logic is admin.fn_role_directory: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "roles/list-roles")


@router.post(
    "/rest/v1/rpc/fn_create_role_and_assign",
    operation_id="roles_create_role",
    summary="Create a role",
    response_model=CreateRoleResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("roles/create-role"),
)
async def create_role(
    request: Request,
    body: CreateRoleRequest,
) -> Response:
    """
    Create a role, set what it can do and optionally give it to people, all in one step.

    Requires: Access Control: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/roles/create-role
    """
    # The logic is admin.fn_create_role_and_assign: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "roles/create-role", body=body)


@router.post(
    "/rest/v1/rpc/fn_save_role_grants",
    operation_id="roles_save_role_permissions",
    summary="Update what a role can do",
    response_model=SaveRolePermissionsResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("roles/save-role-permissions"),
)
async def save_role_permissions(
    request: Request,
    body: SaveRolePermissionsRequest,
) -> Response:
    """
    Add and remove permissions on a role in one step.

    Requires: Access Control: Update.
    Reference: https://druthion-one-docs.netlify.app/apis/roles/save-role-permissions
    """
    # The logic is admin.fn_save_role_grants: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "roles/save-role-permissions", body=body)


@router.post(
    "/rest/v1/rpc/fn_assign_access",
    operation_id="roles_assign_access",
    summary="Give a role to people",
    response_model=AssignAccessResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("roles/assign-access"),
)
async def assign_access(
    request: Request,
    body: AssignAccessRequest,
) -> Response:
    """
    Give one role to several people across one or more organizations. People who already hold it are skipped.

    Requires: Access Control: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/roles/assign-access
    """
    # The logic is admin.fn_assign_access: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "roles/assign-access", body=body)


@router.post(
    "/rest/v1/rpc/fn_remove_access",
    operation_id="roles_remove_access",
    summary="Remove a role from a person",
    response_model=RemoveAccessResponse,
    dependencies=[Depends(rpc_profile("admin"))],
    **documented("roles/remove-access"),
)
async def remove_access(
    request: Request,
    body: RemoveAccessRequest,
) -> Response:
    """
    Remove one role from one person in one organization.

    Requires: Access Control: Delete.
    Reference: https://druthion-one-docs.netlify.app/apis/roles/remove-access
    """
    # The logic is admin.fn_remove_access: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "roles/remove-access", body=body)
