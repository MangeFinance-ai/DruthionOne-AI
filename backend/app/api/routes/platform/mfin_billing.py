"""
MFIN invoices and settlements — 6 documented endpoints.

Raise invoices, record money received and paid, and match them together.
Reference: https://druthion-one-docs.netlify.app/apis/billing

  POST   /rest/v1/rpc/fn_mfin_create_ar_invoice  Create a customer invoice
  POST   /rest/v1/rpc/fn_mfin_create_ap_invoice  Create a vendor invoice
  POST   /rest/v1/rpc/fn_mfin_create_receipt     Record money received
  POST   /rest/v1/rpc/fn_mfin_allocate_receipt   Match a receipt to an invoice
  POST   /rest/v1/rpc/fn_mfin_create_payment     Record money paid
  POST   /rest/v1/rpc/fn_mfin_allocate_payment   Match a payment to an invoice

This module   the routes above; each one validates its request and calls what it documents, as the user
app/api/schemas/platform/mfin_billing.py  the request models those routes validate with, and the response shapes shown in /docs

MFIN invoices and settlements: the routes. Raise invoices, record money received and paid, and match them together.

Every route takes the `apikey` header and the access token (core/dependencies.py).

Each route validates its request against the reference, then calls what the reference
documents for it — a database function, a table, an Edge Function or Supabase Auth — as the
signed-in user, and returns that answer unchanged (core/upstream.py). The business logic is
the SQL and the Edge Functions the app already runs; none of it is repeated here.
"""

from uuid import UUID

from fastapi import APIRouter, Depends, Request, Response

from ....core.documented import documented
from ....core.dependencies import require_access_token, require_api_key, rpc_profile
from ....core.upstream import forward
from ...schemas.platform.mfin_billing import (
    AllocatePaymentRequest,
    AllocatePaymentResponse,
    AllocateReceiptRequest,
    AllocateReceiptResponse,
    CreateCustomerInvoiceRequest,
    CreateVendorInvoiceRequest,
    RecordPaymentRequest,
    RecordReceiptRequest,
)

router = APIRouter(tags=["MFIN invoices and settlements"], dependencies=[Depends(require_api_key), Depends(require_access_token)])


@router.post(
    "/rest/v1/rpc/fn_mfin_create_ar_invoice",
    operation_id="mfin_billing_create_customer_invoice",
    summary="Create a customer invoice",
    response_model=UUID,
    dependencies=[Depends(rpc_profile("mfin"))],
    **documented("billing/create-customer-invoice"),
)
async def create_customer_invoice(
    request: Request,
    body: CreateCustomerInvoiceRequest,
) -> Response:
    """
    Raise an invoice and post it to the ledger. The invoice number and totals are worked out for you.

    Requires: Customer Invoice: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/billing/create-customer-invoice
    """
    # The logic is mfin.fn_mfin_create_ar_invoice: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "billing/create-customer-invoice", body=body)


@router.post(
    "/rest/v1/rpc/fn_mfin_create_ap_invoice",
    operation_id="mfin_billing_create_vendor_invoice",
    summary="Create a vendor invoice",
    response_model=UUID,
    dependencies=[Depends(rpc_profile("mfin"))],
    **documented("billing/create-vendor-invoice"),
)
async def create_vendor_invoice(
    request: Request,
    body: CreateVendorInvoiceRequest,
) -> Response:
    """
    Record a bill from a vendor and post it to the ledger.

    Requires: Vendor Invoice: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/billing/create-vendor-invoice
    """
    # The logic is mfin.fn_mfin_create_ap_invoice: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "billing/create-vendor-invoice", body=body)


@router.post(
    "/rest/v1/rpc/fn_mfin_create_receipt",
    operation_id="mfin_billing_record_receipt",
    summary="Record money received",
    response_model=UUID,
    dependencies=[Depends(rpc_profile("mfin"))],
    **documented("billing/record-receipt"),
)
async def record_receipt(
    request: Request,
    body: RecordReceiptRequest,
) -> Response:
    """
    Record a payment from a customer. Unknown fields are refused.

    Reference: https://druthion-one-docs.netlify.app/apis/billing/record-receipt
    """
    # The logic is mfin.fn_mfin_create_receipt: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "billing/record-receipt", body=body)


@router.post(
    "/rest/v1/rpc/fn_mfin_allocate_receipt",
    operation_id="mfin_billing_allocate_receipt",
    summary="Match a receipt to an invoice",
    response_model=AllocateReceiptResponse,
    dependencies=[Depends(rpc_profile("mfin"))],
    **documented("billing/allocate-receipt"),
)
async def allocate_receipt(
    request: Request,
    body: AllocateReceiptRequest,
) -> Response:
    """
    Apply money received against a customer invoice.

    Reference: https://druthion-one-docs.netlify.app/apis/billing/allocate-receipt
    """
    # The logic is mfin.fn_mfin_allocate_receipt: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "billing/allocate-receipt", body=body)


@router.post(
    "/rest/v1/rpc/fn_mfin_create_payment",
    operation_id="mfin_billing_record_payment",
    summary="Record money paid",
    response_model=UUID,
    dependencies=[Depends(rpc_profile("mfin"))],
    **documented("billing/record-payment"),
)
async def record_payment(
    request: Request,
    body: RecordPaymentRequest,
) -> Response:
    """
    Record a payment to a vendor. Unknown fields are refused.

    Reference: https://druthion-one-docs.netlify.app/apis/billing/record-payment
    """
    # The logic is mfin.fn_mfin_create_payment: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "billing/record-payment", body=body)


@router.post(
    "/rest/v1/rpc/fn_mfin_allocate_payment",
    operation_id="mfin_billing_allocate_payment",
    summary="Match a payment to an invoice",
    response_model=AllocatePaymentResponse,
    dependencies=[Depends(rpc_profile("mfin"))],
    **documented("billing/allocate-payment"),
)
async def allocate_payment(
    request: Request,
    body: AllocatePaymentRequest,
) -> Response:
    """
    Apply money paid against a vendor invoice.

    Reference: https://druthion-one-docs.netlify.app/apis/billing/allocate-payment
    """
    # The logic is mfin.fn_mfin_allocate_payment: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "billing/allocate-payment", body=body)
