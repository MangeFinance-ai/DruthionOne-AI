"""
Organization applications: request and response models for app/api/routes/platform/organization_applications.py.

Request models carry the parameter names, types and required flags the API reference
documents; a request is validated against them before anything is called. Response models
are the top level of the reference's sample response, with every field optional. They are
what /docs shows; the answer itself is passed back as the database or function returned it.
"""

from datetime import datetime
from typing import Any
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field


class ListOrganizationApplicationsRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    organization_application_id: str | None = None
    organization_id: int | None = None
    application_id: int | None = None
    status: bool | None = None
    is_default: bool | None = None
    provisioned_at: str | None = None


class SaveOrganizationApplicationRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_save_organization_application. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_organization_application_id: UUID | None = Field(..., description="Send null to add. Send the ID to update.")
    p_organization_id: int = Field(..., description="The organization.", examples=[1042])
    p_application_id: int = Field(..., description="The application.", examples=[2])
    p_status: bool = Field(..., description="Whether it is active.", examples=[True])
    p_is_default: bool = Field(..., description="Whether it opens by default.", examples=[False])
    p_provisioned_at: datetime = Field(..., description="When it becomes available.", examples=["2026-11-02T09:30:00Z"])
    p_launch_settings: dict[str, Any] = Field(..., description="Optional launch settings.")


class SaveOrganizationApplicationRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    organization_application_id: str | None = None
    organization_id: int | None = None
    application_id: int | None = None
    status: bool | None = None
    is_default: bool | None = None
    provisioned_at: str | None = None
