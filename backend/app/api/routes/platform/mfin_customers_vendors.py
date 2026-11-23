"""
MFIN customers and vendors — 6 documented endpoints.

Keep the customers you bill and the vendors you pay in one trusted list.
Reference: https://druthion-one-docs.netlify.app/apis/customers

  GET    /rest/v1/customer  List customers
  POST   /rest/v1/customer  Create a customer
  PATCH  /rest/v1/customer  Update a customer
  GET    /rest/v1/vendor    List vendors
  POST   /rest/v1/vendor    Create a vendor
  PATCH  /rest/v1/vendor    Update a vendor

This module   the routes above; each one validates its request and calls what it documents, as the user
app/api/schemas/platform/mfin_customers_vendors.py  the request models those routes validate with, and the response shapes shown in /docs

MFIN customers and vendors: the routes. Keep the customers you bill and the vendors you pay in one trusted list.

Every route takes the `apikey` header and the access token (core/dependencies.py).

Each route validates its request against the reference, then calls what the reference
documents for it — a database function, a table, an Edge Function or Supabase Auth — as the
signed-in user, and returns that answer unchanged (core/upstream.py). The business logic is
the SQL and the Edge Functions the app already runs; none of it is repeated here.
"""

from typing import Annotated

from fastapi import APIRouter, Depends, Header, Query, Request, Response

from ....core.documented import documented
from ....core.dependencies import read_profile, require_access_token, require_api_key, write_profile
from ....core.upstream import forward
from ...schemas.platform.mfin_customers_vendors import (
    CreateCustomerRequest,
    CreateCustomerRow,
    CreateVendorRequest,
    CreateVendorRow,
    ListCustomersRow,
    ListVendorsRow,
    UpdateCustomerRequest,
    UpdateCustomerRow,
    UpdateVendorRequest,
    UpdateVendorRow,
)

router = APIRouter(tags=["MFIN customers and vendors"], dependencies=[Depends(require_api_key), Depends(require_access_token)])


@router.get(
    "/rest/v1/customer",
    operation_id="mfin_customers_vendors_list_customers",
    summary="List customers",
    response_model=list[ListCustomersRow],
    dependencies=[Depends(read_profile("mfin"))],
    **documented("customers/list-customers"),
)
async def list_customers(
    request: Request,
    organization_id: Annotated[str, Query(pattern=r"^eq\.[A-Za-z0-9-]+$", description="Use eq. followed by the ID.", examples=["eq.1042"])],
    select: Annotated[str | None, Query(description="The columns to return.", examples=["id,organization_id,customer_code,customer_name,legal_name,default_currency_code,billing_email,status"])] = None,
    limit: Annotated[int | None, Query(description="Rows per page.", examples=[25])] = None,
    offset: Annotated[int | None, Query(description="Rows to skip.", examples=[0])] = None,
) -> Response:
    """
    List the customers in an organization.

    Requires: Customers: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/customers/list-customers

    The whole query string is passed on, so the other filters, `order`, `limit` and `offset` of the
    reference's "Methods and filters" page work. Row Level Security decides what comes back.
    """
    # The logic is mfin.customer (select): called as the signed-in user, its answer returned unchanged.
    return await forward(request, "customers/list-customers", query=request.query_params.multi_items())


@router.post(
    "/rest/v1/customer",
    operation_id="mfin_customers_vendors_create_customer",
    summary="Create a customer",
    response_model=list[CreateCustomerRow],
    dependencies=[Depends(write_profile("mfin"))],
    **documented("customers/create-customer"),
)
async def create_customer(
    request: Request,
    body: CreateCustomerRequest,
    prefer: Annotated[str | None, Header(alias="Prefer", description="Returns the saved record in the response. Use return=representation.")] = None,
) -> Response:
    """
    Add a customer you can invoice.

    Requires: Customers: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/customers/create-customer
    """
    # The logic is mfin.customer (insert): called as the signed-in user, its answer returned unchanged.
    return await forward(request, "customers/create-customer", body=body)


@router.patch(
    "/rest/v1/customer",
    operation_id="mfin_customers_vendors_update_customer",
    summary="Update a customer",
    response_model=list[UpdateCustomerRow],
    dependencies=[Depends(write_profile("mfin"))],
    **documented("customers/update-customer"),
)
async def update_customer(
    request: Request,
    body: UpdateCustomerRequest,
    id_filter: Annotated[str, Query(alias="id", pattern=r"^eq\.[A-Za-z0-9-]+$", description="Use eq. followed by the customer ID.", examples=["eq.7c9e6679-7425-40de-944b-e07fc1f90ae7"])],
    prefer: Annotated[str | None, Header(alias="Prefer", description="Returns the saved record in the response. Use return=representation.")] = None,
) -> Response:
    """
    Change a customer's details. Send only the fields you are changing.

    Requires: Customers: Update.
    Reference: https://druthion-one-docs.netlify.app/apis/customers/update-customer

    Only the documented filter is passed on: a change or a removal addresses the one record it names.
    """
    # The logic is mfin.customer (update): called as the signed-in user, its answer returned unchanged.
    return await forward(request, "customers/update-customer", body=body, query=[("id", id_filter)])


@router.get(
    "/rest/v1/vendor",
    operation_id="mfin_customers_vendors_list_vendors",
    summary="List vendors",
    response_model=list[ListVendorsRow],
    dependencies=[Depends(read_profile("mfin"))],
    **documented("customers/list-vendors"),
)
async def list_vendors(
    request: Request,
    organization_id: Annotated[str, Query(pattern=r"^eq\.[A-Za-z0-9-]+$", description="Use eq. followed by the ID.", examples=["eq.1042"])],
    select: Annotated[str | None, Query(description="The columns to return.", examples=["id,organization_id,vendor_code,vendor_name,legal_name,default_currency_code,vendor_email,status"])] = None,
    limit: Annotated[int | None, Query(description="Rows per page.", examples=[25])] = None,
    offset: Annotated[int | None, Query(description="Rows to skip.", examples=[0])] = None,
) -> Response:
    """
    List the vendors in an organization.

    Requires: Vendors: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/customers/list-vendors

    The whole query string is passed on, so the other filters, `order`, `limit` and `offset` of the
    reference's "Methods and filters" page work. Row Level Security decides what comes back.
    """
    # The logic is mfin.vendor (select): called as the signed-in user, its answer returned unchanged.
    return await forward(request, "customers/list-vendors", query=request.query_params.multi_items())


@router.post(
    "/rest/v1/vendor",
    operation_id="mfin_customers_vendors_create_vendor",
    summary="Create a vendor",
    response_model=list[CreateVendorRow],
    dependencies=[Depends(write_profile("mfin"))],
    **documented("customers/create-vendor"),
)
async def create_vendor(
    request: Request,
    body: CreateVendorRequest,
    prefer: Annotated[str | None, Header(alias="Prefer", description="Returns the saved record in the response. Use return=representation.")] = None,
) -> Response:
    """
    Add a vendor you can pay.

    Requires: Vendors: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/customers/create-vendor
    """
    # The logic is mfin.vendor (insert): called as the signed-in user, its answer returned unchanged.
    return await forward(request, "customers/create-vendor", body=body)


@router.patch(
    "/rest/v1/vendor",
    operation_id="mfin_customers_vendors_update_vendor",
    summary="Update a vendor",
    response_model=list[UpdateVendorRow],
    dependencies=[Depends(write_profile("mfin"))],
    **documented("customers/update-vendor"),
)
async def update_vendor(
    request: Request,
    body: UpdateVendorRequest,
    id_filter: Annotated[str, Query(alias="id", pattern=r"^eq\.[A-Za-z0-9-]+$", description="Use eq. followed by the vendor ID.", examples=["eq.7c9e6679-7425-40de-944b-e07fc1f90ae7"])],
    prefer: Annotated[str | None, Header(alias="Prefer", description="Returns the saved record in the response. Use return=representation.")] = None,
) -> Response:
    """
    Change a vendor's details. Send only the fields you are changing.

    Requires: Vendors: Update.
    Reference: https://druthion-one-docs.netlify.app/apis/customers/update-vendor

    Only the documented filter is passed on: a change or a removal addresses the one record it names.
    """
    # The logic is mfin.vendor (update): called as the signed-in user, its answer returned unchanged.
    return await forward(request, "customers/update-vendor", body=body, query=[("id", id_filter)])
