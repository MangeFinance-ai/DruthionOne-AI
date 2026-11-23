"""
Employees: request and response models for app/api/routes/platform/employees.py.

Request models carry the parameter names, types and required flags the API reference
documents; a request is validated against them before anything is called. Response models
are the top level of the reference's sample response, with every field optional. They are
what /docs shows; the answer itself is passed back as the database or function returned it.
"""

from datetime import date
from typing import Any
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field


class ListEmployeesRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_employee_directory. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_platform_wide: bool | None = Field(default=None, description="Platform administrators only: include every organization.", examples=[False])


class ListEmployeesRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    employee_id: str | None = None
    organization_id: int | None = None
    organization_name: str | None = None
    employee_number: str | None = None
    first_name: str | None = None
    last_name: str | None = None
    work_email: str | None = None
    title: str | None = None


class CreateEmployeeWithLoginEmployee(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    first_name: str | None = None
    middle_name: Any = None
    last_name: str | None = None
    preferred_name: Any = None
    work_email: str | None = None
    work_phone: Any = None
    title: str | None = None
    department_id: Any = None
    job_id: Any = None
    manager_employee_id: Any = None
    employment_type: str | None = None
    employment_status: str | None = None
    hire_date: date | None = None
    work_location_id: Any = None


class CreateEmployeeWithLoginAccessItem(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    applicationId: int | None = None
    roleId: int | None = None


class CreateEmployeeWithLoginRequest(BaseModel):
    """Body of POST /functions/v1/provision-employee. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    employee: CreateEmployeeWithLoginEmployee = Field(..., description="The employee's details.")
    loginEmail: str = Field(..., description="The sign-in email.", examples=["jordan.lee@example.com"])
    password: str = Field(..., description="A temporary password. The person must replace it at first sign-in.")
    access: list[CreateEmployeeWithLoginAccessItem] | None = Field(default=None, description="Roles to give, up to 50.")
    clientRequestId: UUID = Field(..., description="A new UUID for this attempt. Sending the same one again will not create a duplicate.", examples=["16fd2706-8baf-433b-82eb-8c7fada847da"])


class CreateEmployeeWithLoginResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    success: bool | None = None
    employee_id: str | None = None
    employee_number: str | None = None
    login_mode: str | None = None
    auth_user_id: str | None = None
    roles_granted: int | None = None


class CreateEmployeePayloadEmployee(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    first_name: str | None = None
    middle_name: Any = None
    last_name: str | None = None
    preferred_name: Any = None
    work_email: str | None = None
    work_phone: Any = None
    title: str | None = None
    department_id: Any = None
    job_id: Any = None
    manager_employee_id: Any = None
    employment_type: str | None = None
    employment_status: str | None = None
    hire_date: date | None = None
    work_location_id: Any = None


class CreateEmployeePayloadLogin(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    mode: str | None = None


class CreateEmployeePayload(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    employee: CreateEmployeePayloadEmployee | None = None
    login: CreateEmployeePayloadLogin | None = None
    access: list[Any] | None = None
    client_request_id: UUID | None = None


class CreateEmployeeRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_provision_employee. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_payload: CreateEmployeePayload = Field(..., description="The employee, login mode, roles and a request ID.")


class CreateEmployeeResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    employee_id: str | None = None
    employee_number: str | None = None
    login_mode: str | None = None
    auth_user_id: Any = None
    roles_granted: int | None = None


class UpdateEmployeeRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_update_employee. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_employee_id: UUID = Field(..., description="The employee.", examples=["7c9e6679-7425-40de-944b-e07fc1f90ae7"])
    p_changes: dict[str, Any] = Field(..., description="Allowed fields: first_name, middle_name, last_name, preferred_name, work_email, work_phone, title, department_id, job_id, manager_employee_id, employment_type, hire_date, work_location_id.")


class UpdateEmployeeResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    employee_id: str | None = None
    title: str | None = None


class EmployeeAccessRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_employee_access. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_employee_id: UUID = Field(..., description="The employee.", examples=["7c9e6679-7425-40de-944b-e07fc1f90ae7"])


class EmployeeAccessRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    application_id: int | None = None
    application_code: str | None = None
    application_name: str | None = None
    role_id: int | None = None
    role_code: str | None = None
    role_name: str | None = None
    role_scope: str | None = None
    can_change: bool | None = None


class AssignableRolesRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    application_id: int | None = None
    application_code: str | None = None
    application_name: str | None = None
    role_id: int | None = None
    role_code: str | None = None
    role_name: str | None = None
    role_scope: str | None = None
    is_default: bool | None = None
    can_assign: bool | None = None
    access_preview: list[Any] | None = None


class GrantEmployeeRoleRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_grant_employee_role. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_employee_id: UUID = Field(..., description="The employee.", examples=["7c9e6679-7425-40de-944b-e07fc1f90ae7"])
    p_application_id: int = Field(..., description="The application.", examples=[2])
    p_role_id: int = Field(..., description="The role.", examples=[7])


class GrantEmployeeRoleResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    employee_id: str | None = None
    role_id: int | None = None
    rows_created: int | None = None
    role_ids: list[Any] | None = None


class RevokeEmployeeRoleRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_revoke_employee_role. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_employee_id: UUID = Field(..., description="The employee.", examples=["7c9e6679-7425-40de-944b-e07fc1f90ae7"])
    p_role_id: int = Field(..., description="The role.", examples=[7])


class RevokeEmployeeRoleResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    employee_id: str | None = None
    role_id: int | None = None
    rows_deactivated: int | None = None
