"""
Organizations: request and response models for app/api/routes/platform/organizations.py.

Request models carry the parameter names, types and required flags the API reference
documents; a request is validated against them before anything is called. Response models
are the top level of the reference's sample response, with every field optional. They are
what /docs shows; the answer itself is passed back as the database or function returned it.
"""

from datetime import date
from typing import Any

from pydantic import BaseModel, ConfigDict, Field


class ListOrganizationsRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    organization_id: int | None = None
    parent_organization_id: Any = None
    organization_code: str | None = None
    organization_name: str | None = None
    status: bool | None = None
    depth: int | None = None


class GetOrganizationRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    organization_id: int | None = None
    organization_code: str | None = None
    organization_name: str | None = None
    status: bool | None = None
    parent_organization_id: int | None = None


class CreateOrganizationRequest(BaseModel):
    """Body of POST /functions/v1/onboard-organization. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    parentOrganizationId: int | None = Field(default=None, description="Parent organization. Leave out to create a top-level organization, if you are allowed to.", examples=[1001])
    organizationCode: str = Field(..., description="A short unique code.", examples=["ACME-01"])
    organizationName: str = Field(..., description="The display name.", examples=["Acme Operations"])
    organizationType: str | None = Field(default=None, description="Currently always OPERATING_ENTITY.", examples=["OPERATING_ENTITY"])
    countryId: int = Field(..., description="Country ID.", examples=[101])
    stateId: int = Field(..., description="State ID.", examples=[36])
    cityId: int = Field(..., description="City ID.", examples=[4460])
    timeZone: str | None = Field(default=None, description="IANA time zone.", examples=["Asia/Kolkata"])
    currencyCode: str | None = Field(default=None, description="Currency code.", examples=["INR"])
    currencySymbol: str | None = Field(default=None, description="Currency symbol.", examples=["₹"])
    applicationIds: list[int] | None = Field(default=None, description="Applications to make available.")
    adminEmail: str = Field(..., description="The administrator's sign-in email.", examples=["admin@example.com"])
    adminDisplayName: str = Field(..., description="The administrator's display name.", examples=["Jordan Lee"])
    adminFirstName: str = Field(..., description="First name.", examples=["Jordan"])
    adminLastName: str = Field(..., description="Last name.", examples=["Lee"])
    adminEmploymentType: str | None = Field(default=None, description="Defaults to employee.", examples=["employee"])
    adminEmploymentStatus: str | None = Field(default=None, description="Defaults to active.", examples=["active"])
    adminHireDate: date = Field(..., description="Hire date, YYYY-MM-DD.", examples=["2026-11-02"])
    adminPassword: str = Field(..., description="A temporary password. At least 6 characters with a letter and a number. The administrator must replace it at first sign-in.")


class CreateOrganizationResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    success: bool | None = None
    organization_id: int | None = None
    organization_code: str | None = None
    organization_name: str | None = None
    parent_organization_id: int | None = None
    employee_id: str | None = None
    employee_number: str | None = None
    org_admin_role_id: int | None = None
    applications: list[dict[str, Any]] | None = None
    resumed: bool | None = None


class CreateChildOrganizationRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_create_descendant_organization. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_parent_organization_id: int = Field(..., description="The parent organization.", examples=[1001])
    p_organization_code: str = Field(..., description="A short unique code for the organization.", examples=["ACME-01"])
    p_organization_name: str = Field(..., description="The organization's display name.", examples=["Acme Operations"])
    p_organization_type: str = Field(..., description="Currently always OPERATING_ENTITY.", examples=["OPERATING_ENTITY"])
    p_country_id: int = Field(..., description="Country ID.", examples=[101])
    p_state_id: int = Field(..., description="State ID, which must belong to the country.", examples=[36])
    p_city_id: int = Field(..., description="City ID, which must belong to the state.", examples=[4460])
    p_time_zone: str = Field(..., description="IANA time zone.", examples=["Asia/Kolkata"])
    p_currency_code: str = Field(..., description="Currency code.", examples=["INR"])
    p_currency_symbol: str = Field(..., description="Currency symbol.", examples=["₹"])


class CreateChildOrganizationResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    organization_id: int | None = None
    organization_code: str | None = None
    organization_name: str | None = None
    organization_type: str | None = None
    parent_organization_id: int | None = None
    tenant_root_organization_id: int | None = None
    status: bool | None = None
    display_order: int | None = None


class CreateAndEntitleOrganizationRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_provision_organization. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_parent_organization_id: int = Field(..., description="The parent organization.", examples=[1001])
    p_organization_code: str = Field(..., description="A short unique code for the organization.", examples=["ACME-01"])
    p_organization_name: str = Field(..., description="The organization's display name.", examples=["Acme Operations"])
    p_organization_type: str | None = Field(default=None, description="Currently always OPERATING_ENTITY.", examples=["OPERATING_ENTITY"])
    p_country_id: int | None = Field(default=None, description="Country ID.", examples=[101])
    p_state_id: int | None = Field(default=None, description="State ID, which must belong to the country.", examples=[36])
    p_city_id: int | None = Field(default=None, description="City ID, which must belong to the state.", examples=[4460])
    p_time_zone: str | None = Field(default=None, description="IANA time zone.", examples=["Asia/Kolkata"])
    p_currency_code: str | None = Field(default=None, description="Currency code.", examples=["INR"])
    p_currency_symbol: str | None = Field(default=None, description="Currency symbol.", examples=["₹"])
    p_application_ids: list[int] | None = Field(default=None, description="Applications to make available.")


class CreateAndEntitleOrganizationResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    organization_id: int | None = None
    organization_code: str | None = None
    organization_name: str | None = None
    organization_type: str | None = None
    parent_organization_id: int | None = None
    tenant_root_organization_id: int | None = None
    status: bool | None = None
    display_order: int | None = None
    applications_provisioned: int | None = None
    org_admin_role_id: int | None = None


class CreateTopLevelOrganizationRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_provider_create_organization. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_organization_code: str = Field(..., description="A short unique code for the organization.", examples=["ACME-01"])
    p_organization_name: str = Field(..., description="The organization's display name.", examples=["Acme Operations"])
    p_organization_type: str = Field(..., description="Currently always OPERATING_ENTITY.", examples=["OPERATING_ENTITY"])
    p_country_id: int = Field(..., description="Country ID.", examples=[101])
    p_state_id: int = Field(..., description="State ID, which must belong to the country.", examples=[36])
    p_city_id: int = Field(..., description="City ID, which must belong to the state.", examples=[4460])
    p_time_zone: str = Field(..., description="IANA time zone.", examples=["Asia/Kolkata"])
    p_currency_code: str = Field(..., description="Currency code.", examples=["INR"])
    p_currency_symbol: str = Field(..., description="Currency symbol.", examples=["₹"])


class CreateTopLevelOrganizationResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    organization_id: int | None = None
    organization_code: str | None = None
    organization_name: str | None = None
    organization_type: str | None = None
    parent_organization_id: int | None = None
    tenant_root_organization_id: int | None = None
    status: bool | None = None
    display_order: int | None = None


class UpdateOrganizationRequest(BaseModel):
    """Body of PATCH /rest/v1/organization. The reference lists these fields; other columns of the record are accepted too."""

    model_config = ConfigDict(extra="allow")

    organization_name: str | None = Field(default=None, description="New display name.", examples=["Acme Operations India"])
    time_zone: str | None = Field(default=None, description="IANA time zone.", examples=["Asia/Kolkata"])
    currency_code: str | None = Field(default=None, description="Currency code.", examples=["INR"])
    currency_symbol: str | None = Field(default=None, description="Currency symbol.", examples=["₹"])


class UpdateOrganizationRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    organization_id: int | None = None
    organization_name: str | None = None
    time_zone: str | None = None
    currency_code: str | None = None
    currency_symbol: str | None = None


class ReorderOrganizationRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_move_organization_sibling. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_organization_id: int = Field(..., description="The organization to move.", examples=[1042])
    p_direction: str = Field(..., description="up or down.", examples=["up"])


class ReorderOrganizationResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    ok: bool | None = None
    organization_id: int | None = None
    swapped_with_organization_id: int | None = None
    direction: str | None = None


class OrganizationStatusImpactRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_organization_status_impact. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_organization_id: int = Field(..., description="The organization to check.", examples=[1042])


class OrganizationStatusImpactResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    organization_id: int | None = None
    organization_code: str | None = None
    organization_name: str | None = None
    current_status: bool | None = None
    effectively_active: bool | None = None
    descendant_count: int | None = None
    affected_user_count: int | None = None
    active_application_count: int | None = None


class SetOrganizationStatusRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_set_organization_status. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_organization_id: int = Field(..., description="The organization to change.", examples=[1042])
    p_status: bool = Field(..., description="true for active, false for inactive.", examples=[False])
    p_reason: str | None = Field(default=None, description="Why the status is changing.", examples=["Business unit closed"])


class SetOrganizationStatusResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    changed: bool | None = None
    previous_status: bool | None = None
    new_status: bool | None = None
    audit_reference: str | None = None


class PreviewOrganizationDeletionRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_preview_organization_deletion. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_organization_id: int = Field(..., description="The organization to check.", examples=[1042])


class PreviewOrganizationDeletionResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    organization_id: int | None = None
    organization_code: str | None = None
    organization_name: str | None = None
    descendant_count: int | None = None
    login_count: int | None = None
    employee_count: int | None = None
    organization_owned_role_count: int | None = None
    application_assignment_count: int | None = None
    location_count: int | None = None
    already_deletion_pending: bool | None = None


class DeleteOrganizationPermanentlyRequest(BaseModel):
    """Body of POST /functions/v1/delete-organization. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    organizationId: int = Field(..., description="The organization to delete.", examples=[1042])
    confirmation: str = Field(..., description="The confirmation text the product asks for.", examples=["ACME-01"])
    reason: str = Field(..., description="Why it is being deleted.", examples=["Created by mistake"])


class DeleteOrganizationPermanentlyResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    success: bool | None = None
    organization_id: int | None = None
    organization_code: str | None = None
    organization_name: str | None = None
    auth_cleanup: list[Any] | None = None
    auth_cleanup_failures: int | None = None
    auth_cleanup_recorded: bool | None = None
