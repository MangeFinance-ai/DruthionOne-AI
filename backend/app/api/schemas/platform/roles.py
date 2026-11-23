"""
Roles and access: request and response models for app/api/routes/platform/roles.py.

Request models carry the parameter names, types and required flags the API reference
documents; a request is validated against them before anything is called. Response models
are the top level of the reference's sample response, with every field optional. They are
what /docs shows; the answer itself is passed back as the database or function returned it.
"""

from typing import Any
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field


class ListRolesRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    role_id: int | None = None
    role_code: str | None = None
    role_name: str | None = None
    role_description: str | None = None
    organization_id: Any = None
    organization_name: Any = None
    application_id: int | None = None
    application_name: str | None = None
    status: bool | None = None
    scope: str | None = None
    is_protected: bool | None = None


class CreateRoleGrantsItem(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    interface_id: int | None = None
    privilege_id: int | None = None


class CreateRoleRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_create_role_and_assign. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_organization_id: int = Field(..., description="The organization that owns the role.", examples=[1042])
    p_application_id: int = Field(..., description="The application the role belongs to.", examples=[2])
    p_role_code: str = Field(..., description="A short unique code.", examples=["FIELD_LEAD"])
    p_role_name: str = Field(..., description="The display name.", examples=["Field Lead"])
    p_role_description: str = Field(..., description="What the role is for.", examples=["Leads field teams."])
    p_grants: list[CreateRoleGrantsItem] = Field(..., description="The screen and permission pairs this role allows.")
    p_auth_user_ids: list[UUID] | None = Field(default=None, description="People to give the role to now.")


class CreateRoleResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    role_id: int | None = None
    role_code: str | None = None
    organization_id: int | None = None
    application_id: int | None = None
    grants_added: int | None = None
    users_processed: int | None = None
    organizations_processed: int | None = None
    rows_created: int | None = None
    rows_skipped_existing: int | None = None


class SaveRolePermissionsInsertItem(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    interface_id: int | None = None
    privilege_id: int | None = None


class SaveRolePermissionsRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_save_role_grants. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_role_id: int = Field(..., description="The role.", examples=[88])
    p_insert: list[SaveRolePermissionsInsertItem] = Field(..., description="Permissions to add.")
    p_delete_ids: list[int] = Field(..., description="IDs of permissions to remove.")


class SaveRolePermissionsResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    grants_added: int | None = None
    grants_removed: int | None = None


class AssignAccessRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_assign_access. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_auth_user_ids: list[UUID] = Field(..., description="The people.")
    p_organization_ids: list[int] = Field(..., description="The organizations.")
    p_role_id: int = Field(..., description="The role.", examples=[88])


class AssignAccessResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    role_id: int | None = None
    users_processed: int | None = None
    organizations_processed: int | None = None
    rows_created: int | None = None
    rows_skipped_existing: int | None = None


class RemoveAccessRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_remove_access. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_auth_user_id: UUID = Field(..., description="The person.", examples=["7c9e6679-7425-40de-944b-e07fc1f90ae7"])
    p_organization_id: int = Field(..., description="The organization.", examples=[1042])
    p_role_id: int = Field(..., description="The role.", examples=[88])


class RemoveAccessResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    ok: bool | None = None
    action: str | None = None
    audit_reference: str | None = None
    auth_user_id: str | None = None
    organization_id: int | None = None
    role_id: int | None = None
    rows_deactivated: int | None = None
    completed_at: str | None = None
