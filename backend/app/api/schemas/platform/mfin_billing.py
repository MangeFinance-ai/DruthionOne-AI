"""
MFIN invoices and settlements: request and response models for app/api/routes/platform/mfin_billing.py.

Request models carry the parameter names, types and required flags the API reference
documents; a request is validated against them before anything is called. Response models
are the top level of the reference's sample response, with every field optional. They are
what /docs shows; the answer itself is passed back as the database or function returned it.
"""

from datetime import date
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field


class CreateCustomerInvoiceHeader(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    legalEntityId: UUID | None = None
    customerId: UUID | None = None
    accountingBookId: UUID | None = None
    accountingPeriodId: UUID | None = None
    paymentTermId: UUID | None = None
    invoiceDate: date | None = None
    dueDate: date | None = None


class CreateCustomerInvoiceLinesItem(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    description: str | None = None
    quantity: str | None = None
    unitPrice: str | None = None
    taxAmount: str | None = None
    projectId: UUID | None = None
    revenueAccountId: UUID | None = None


class CreateCustomerInvoiceRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_mfin_create_ar_invoice. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_header: CreateCustomerInvoiceHeader = Field(..., description="Invoice details. All IDs are UUIDs.")
    p_lines: list[CreateCustomerInvoiceLinesItem] = Field(..., description="Invoice lines. Quantities and amounts are sent as text.")


class CreateVendorInvoiceHeader(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    legalEntityId: UUID | None = None
    vendorId: UUID | None = None
    accountingBookId: UUID | None = None
    accountingPeriodId: UUID | None = None
    paymentTermId: UUID | None = None
    vendorInvoiceNumber: str | None = None
    invoiceDate: date | None = None
    dueDate: date | None = None


class CreateVendorInvoiceLinesItem(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    description: str | None = None
    quantity: str | None = None
    unitPrice: str | None = None
    taxAmount: str | None = None
    projectId: UUID | None = None
    expenseOrAssetAccountId: UUID | None = None


class CreateVendorInvoiceRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_mfin_create_ap_invoice. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_header: CreateVendorInvoiceHeader = Field(..., description="Invoice details, including the vendor's own invoice number.")
    p_lines: list[CreateVendorInvoiceLinesItem] = Field(..., description="Invoice lines.")


class RecordReceiptPayload(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    legalEntityId: UUID | None = None
    customerId: UUID | None = None
    accountingBookId: UUID | None = None
    accountingPeriodId: UUID | None = None
    receiptDate: date | None = None
    transactionCurrencyCode: str | None = None
    transactionAmount: str | None = None
    paymentMethodCode: str | None = None
    bankOrCashAccountId: UUID | None = None
    referenceNumber: str | None = None


class RecordReceiptRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_mfin_create_receipt. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_payload: RecordReceiptPayload = Field(..., description="All IDs are UUIDs and amounts are text.")


class AllocateReceiptPayload(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    receiptId: UUID | None = None
    arInvoiceId: UUID | None = None
    allocationAmount: str | None = None
    allocationDate: date | None = None


class AllocateReceiptRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_mfin_allocate_receipt. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_payload: AllocateReceiptPayload = Field(..., description="The receipt, invoice, amount and date.")


class AllocateReceiptResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    allocationId: str | None = None
    arInvoiceId: str | None = None
    invoicePaid: str | None = None
    invoiceOutstanding: str | None = None
    receiptId: str | None = None
    receiptApplied: str | None = None
    receiptUnapplied: str | None = None


class RecordPaymentPayload(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    legalEntityId: UUID | None = None
    vendorId: UUID | None = None
    accountingBookId: UUID | None = None
    accountingPeriodId: UUID | None = None
    paymentDate: date | None = None
    transactionCurrencyCode: str | None = None
    transactionAmount: str | None = None
    paymentMethodCode: str | None = None
    bankOrCashAccountId: UUID | None = None
    referenceNumber: str | None = None


class RecordPaymentRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_mfin_create_payment. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_payload: RecordPaymentPayload = Field(..., description="All IDs are UUIDs and amounts are text.")


class AllocatePaymentPayload(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    paymentId: UUID | None = None
    apInvoiceId: UUID | None = None
    allocationAmount: str | None = None
    allocationDate: date | None = None


class AllocatePaymentRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_mfin_allocate_payment. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_payload: AllocatePaymentPayload = Field(..., description="The payment, invoice, amount and date.")


class AllocatePaymentResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    allocationId: str | None = None
    apInvoiceId: str | None = None
    invoicePaid: str | None = None
    invoiceOutstanding: str | None = None
    paymentId: str | None = None
    paymentApplied: str | None = None
    paymentUnapplied: str | None = None
