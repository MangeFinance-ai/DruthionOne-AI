"""
Session and context: request and response models for app/api/routes/platform/session.py.

Request models carry the parameter names, types and required flags the API reference
documents; a request is validated against them before anything is called. Response models
are the top level of the reference's sample response, with every field optional. They are
what /docs shows; the answer itself is passed back as the database or function returned it.
"""

from typing import Any

from pydantic import BaseModel, ConfigDict, Field


class CurrentAccessRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_current_identity_and_access. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_organization_id: int | None = Field(default=None, description="Return details for this organization instead of the active one.")


class CurrentAccessResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    principal: dict[str, Any] | None = None
    has_access: bool | None = None
    access_blockers: list[Any] | None = None
    organizations: list[dict[str, Any]] | None = None
    active_context: dict[str, Any] | None = None
    applications: list[Any] | None = None


class SwitchOrganizationRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_switch_organization. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_organization_id: int = Field(..., description="The organization to work in.", examples=[1042])


class SwitchApplicationRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_switch_application. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_application_id: int = Field(..., description="The application to work in.", examples=[2])
