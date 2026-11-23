"""
Employees — 8 documented endpoints.

Create people, give them a sign-in, keep their records current and manage their access.
Reference: https://druthion-one-docs.netlify.app/apis/employees

  POST   /rest/v1/rpc/fn_employee_directory    List employees
  POST   /functions/v1/provision-employee      Create an employee with a sign-in
  POST   /rest/v1/rpc/fn_provision_employee    Create an employee without a sign-in
  POST   /rest/v1/rpc/fn_update_employee       Update an employee
  POST   /rest/v1/rpc/fn_employee_access       Get an employee's roles
  POST   /rest/v1/rpc/fn_assignable_roles      List roles you can give
  POST   /rest/v1/rpc/fn_grant_employee_role   Give an employee a role
  POST   /rest/v1/rpc/fn_revoke_employee_role  Remove an employee's role

This module   the routes above; each one validates its request and calls what it documents, as the user
app/api/schemas/platform/employees.py  the request models those routes validate with, and the response shapes shown in /docs

Employees: the routes. Create people, give them a sign-in, keep their records current and manage their access.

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
from ...schemas.platform.employees import (
    AssignableRolesRow,
    CreateEmployeeRequest,
    CreateEmployeeResponse,
    CreateEmployeeWithLoginRequest,
    CreateEmployeeWithLoginResponse,
    EmployeeAccessRequest,
    EmployeeAccessRow,
    GrantEmployeeRoleRequest,
    GrantEmployeeRoleResponse,
    ListEmployeesRequest,
    ListEmployeesRow,
    RevokeEmployeeRoleRequest,
    RevokeEmployeeRoleResponse,
    UpdateEmployeeRequest,
    UpdateEmployeeResponse,
)

router = APIRouter(tags=["Employees"], dependencies=[Depends(require_api_key), Depends(require_access_token)])


@router.post(
    "/rest/v1/rpc/fn_employee_directory",
    operation_id="employees_list_employees",
    summary="List employees",
    response_model=list[ListEmployeesRow],
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("employees/list-employees"),
)
async def list_employees(
    request: Request,
    body: ListEmployeesRequest,
) -> Response:
    """
    List the employees in your active organization.

    Requires: Employees: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/employees/list-employees
    """
    # The logic is wfo.fn_employee_directory: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "employees/list-employees", body=body)


@router.post(
    "/functions/v1/provision-employee",
    operation_id="employees_create_employee_with_login",
    summary="Create an employee with a sign-in",
    response_model=CreateEmployeeWithLoginResponse,
    **documented("employees/create-employee-with-login"),
)
async def create_employee_with_login(
    request: Request,
    body: CreateEmployeeWithLoginRequest,
) -> Response:
    """
    Creates the employee, their sign-in and their roles together. If any part fails, nothing is saved.

    Requires: Employees: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/employees/create-employee-with-login
    """
    # The logic is Edge Function provision-employee: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "employees/create-employee-with-login", body=body)


@router.post(
    "/rest/v1/rpc/fn_provision_employee",
    operation_id="employees_create_employee",
    summary="Create an employee without a sign-in",
    response_model=CreateEmployeeResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("employees/create-employee"),
)
async def create_employee(
    request: Request,
    body: CreateEmployeeRequest,
) -> Response:
    """
    Create an employee record only. You can add a sign-in later.

    Requires: Employees: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/employees/create-employee
    """
    # The logic is wfo.fn_provision_employee: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "employees/create-employee", body=body)


@router.post(
    "/rest/v1/rpc/fn_update_employee",
    operation_id="employees_update_employee",
    summary="Update an employee",
    response_model=UpdateEmployeeResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("employees/update-employee"),
)
async def update_employee(
    request: Request,
    body: UpdateEmployeeRequest,
) -> Response:
    """
    Change an employee's details. Send only the fields you are changing.

    Requires: Employees: Update.
    Reference: https://druthion-one-docs.netlify.app/apis/employees/update-employee
    """
    # The logic is wfo.fn_update_employee: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "employees/update-employee", body=body)


@router.post(
    "/rest/v1/rpc/fn_employee_access",
    operation_id="employees_employee_access",
    summary="Get an employee's roles",
    response_model=list[EmployeeAccessRow],
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("employees/employee-access"),
)
async def employee_access(
    request: Request,
    body: EmployeeAccessRequest,
) -> Response:
    """
    See which roles an employee holds in each application.

    Reference: https://druthion-one-docs.netlify.app/apis/employees/employee-access
    """
    # The logic is wfo.fn_employee_access: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "employees/employee-access", body=body)


@router.post(
    "/rest/v1/rpc/fn_assignable_roles",
    operation_id="employees_assignable_roles",
    summary="List roles you can give",
    response_model=list[AssignableRolesRow],
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("employees/assignable-roles"),
)
async def assignable_roles(
    request: Request,
) -> Response:
    """
    List the roles you are allowed to give, with a preview of what each one allows.

    Reference: https://druthion-one-docs.netlify.app/apis/employees/assignable-roles
    """
    # The logic is wfo.fn_assignable_roles: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "employees/assignable-roles")


@router.post(
    "/rest/v1/rpc/fn_grant_employee_role",
    operation_id="employees_grant_employee_role",
    summary="Give an employee a role",
    response_model=GrantEmployeeRoleResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("employees/grant-employee-role"),
)
async def grant_employee_role(
    request: Request,
    body: GrantEmployeeRoleRequest,
) -> Response:
    """
    Add a role to an employee who has a sign-in.

    Reference: https://druthion-one-docs.netlify.app/apis/employees/grant-employee-role
    """
    # The logic is wfo.fn_grant_employee_role: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "employees/grant-employee-role", body=body)


@router.post(
    "/rest/v1/rpc/fn_revoke_employee_role",
    operation_id="employees_revoke_employee_role",
    summary="Remove an employee's role",
    response_model=RevokeEmployeeRoleResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("employees/revoke-employee-role"),
)
async def revoke_employee_role(
    request: Request,
    body: RevokeEmployeeRoleRequest,
) -> Response:
    """
    Take a role away from an employee.

    Reference: https://druthion-one-docs.netlify.app/apis/employees/revoke-employee-role
    """
    # The logic is wfo.fn_revoke_employee_role: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "employees/revoke-employee-role", body=body)
