import re
from dataclasses import dataclass, field, replace
from datetime import date
from decimal import Decimal

from ..security.guardrails import untrusted_text
from ..security.identity import Caller
from .money import parse_stored, sum_active, unapplied
from .reads import DataAccessError, UserSupabase

UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", re.IGNORECASE)

# The columns the Receipts screen reads (AR_RECEIPT_LIST_COLUMNS in mfin-settlement.gateway.ts),
# minus the ids this service has no use for.
RECEIPT_COLUMNS = (
    "id,receipt_number,customer_id,receipt_date,transaction_currency_code,transaction_amount,"
    "payment_method_code,reference_number,status_code,status"
)
ALLOCATION_COLUMNS = "id,receipt_id,ar_invoice_id,allocated_txn_amount,status"


@dataclass(frozen=True)
class AppliedInvoice:
    invoice_number: str | None
    amount: Decimal


@dataclass(frozen=True)
class ReceiptFacts:
    """One posted customer receipt, as read with the user's own token. Every figure is from the database."""

    id: str
    receipt_number: str
    receipt_date: str
    currency: str | None
    amount: Decimal
    payment_method: str | None
    payment_reference: str | None
    status_code: str
    customer_id: str
    customer_name: str | None = None
    contact_name: str | None = None
    billing_email: str | None = None
    applied_invoices: list[AppliedInvoice] = field(default_factory=list)
    applied: Decimal = Decimal("0")
    unapplied: Decimal = Decimal("0")

    @property
    def is_void(self) -> bool:
        return self.status_code == "VOID"


def _text(value: object) -> str | None:
    """
    A text column, as this service will show it.

    ⚠️ A DATABASE FIELD IS SOMEONE'S TYPING, NOT AN INSTRUCTION. A customer name or a
       payment reference can hold anything a person — or an import — put there. It is
       shown on one line with hidden characters removed (guardrails.untrusted_text), so a
       name cannot add a paragraph of its own to a draft email.
    """
    return untrusted_text(value, 200)


def _in_list(ids: list[str]) -> str:
    # Only database-issued uuids ever reach a filter; anything else is dropped, not quoted.
    return "in.(" + ",".join(i for i in ids if UUID.match(i)) + ")"


def _receipt_from_row(row: dict) -> ReceiptFacts | None:
    amount = parse_stored(row.get("transaction_amount"))
    if amount is None or not _text(row.get("id")):
        return None
    return ReceiptFacts(
        id=str(row["id"]),
        receipt_number=_text(row.get("receipt_number")) or "Not available",
        receipt_date=_text(row.get("receipt_date")) or "",
        currency=_text(row.get("transaction_currency_code")),
        amount=amount,
        payment_method=_text(row.get("payment_method_code")),
        payment_reference=_text(row.get("reference_number")),
        status_code=_text(row.get("status_code")) or "",
        customer_id=_text(row.get("customer_id")) or "",
    )


async def read_customers(sb: UserSupabase, ids: list[str]) -> dict[str, dict]:
    """
    Customer name and billing contact, keyed by id.

    ⚠️ A REFUSED CUSTOMER READ IS NOT A FAILED RUN. A user may hold Receipts READ without
       Customer READ; RLS then returns nothing (or refuses), and the email is drafted
       without a name or recipient — the drawer says so. If the contact columns are not
       readable the name alone is retried, so a missing column cannot hide the name too.
    """
    wanted = [i for i in dict.fromkeys(ids) if UUID.match(i)]
    if not wanted:
        return {}
    for columns in ("id,customer_name,billing_email,primary_contact_name", "id,customer_name"):
        try:
            rows = await sb.select("mfin", "customer", {"select": columns, "id": _in_list(wanted)})
        except DataAccessError:
            continue
        return {str(r.get("id")): r for r in rows}
    return {}


async def read_applied_invoices(sb: UserSupabase, receipt_ids: list[str]) -> dict[str, list[AppliedInvoice]]:
    """ACTIVE allocations per receipt, with the invoice's own number (never its uuid)."""
    ids = [i for i in receipt_ids if UUID.match(i)]
    if not ids:
        return {}
    allocations = await sb.select(
        "mfin", "receipt_allocation", {"select": ALLOCATION_COLUMNS, "receipt_id": _in_list(ids), "status": "eq.ACTIVE"}
    )
    invoice_ids = [str(a.get("ar_invoice_id")) for a in allocations if a.get("ar_invoice_id")]
    numbers: dict[str, str] = {}
    if invoice_ids:
        try:
            invoices = await sb.select("mfin", "ar_invoice", {"select": "id,invoice_number", "id": _in_list(invoice_ids)})
            numbers = {str(i.get("id")): n for i in invoices if (n := _text(i.get("invoice_number")))}
        except DataAccessError:
            numbers = {}  # the amounts still stand; the numbers print as "Not available"
    grouped: dict[str, list[AppliedInvoice]] = {}
    for a in allocations:
        amount = parse_stored(a.get("allocated_txn_amount"))
        if amount is None or a.get("status") != "ACTIVE":
            continue
        grouped.setdefault(str(a.get("receipt_id")), []).append(
            AppliedInvoice(invoice_number=numbers.get(str(a.get("ar_invoice_id"))), amount=amount)
        )
    return grouped


def _with_customer_and_allocations(
    receipt: ReceiptFacts, customer: dict | None, applied_invoices: list[AppliedInvoice]
) -> ReceiptFacts:
    applied = sum_active([("ACTIVE", a.amount) for a in applied_invoices])
    return replace(
        receipt,
        customer_name=_text((customer or {}).get("customer_name")),
        contact_name=_text((customer or {}).get("primary_contact_name")),
        billing_email=_text((customer or {}).get("billing_email")),
        applied_invoices=applied_invoices,
        applied=applied,
        unapplied=unapplied(receipt.status_code, receipt.amount, applied),
    )


async def load_receipt(sb: UserSupabase, caller: Caller, receipt_id: str) -> ReceiptFacts | None:
    """
    One receipt in the caller's ACTIVE organization, or None if they cannot see it.

    ⚠️ `organization_id` NARROWS, RLS DECIDES. The filter keeps a user granted in several
       organizations to the one they are working in (the print path refuses such a session
       for the same reason); it grants nothing RLS would not.
    """
    if not UUID.match(receipt_id):
        return None
    rows = await sb.select(
        "mfin",
        "receipt",
        {"select": RECEIPT_COLUMNS, "id": f"eq.{receipt_id}", "organization_id": f"eq.{caller.organization_id}"},
    )
    receipt = _receipt_from_row(rows[0]) if rows else None
    if receipt is None:
        return None
    customers = await read_customers(sb, [receipt.customer_id])
    applied = await read_applied_invoices(sb, [receipt.id])
    return _with_customer_and_allocations(receipt, customers.get(receipt.customer_id), applied.get(receipt.id, []))


async def search_receipts(
    sb: UserSupabase,
    caller: Caller,
    *,
    amount: Decimal | None,
    date_from: date | None,
    date_to: date | None,
    limit: int = 50,
) -> list[ReceiptFacts]:
    """
    Receipts in the active organization with exactly this amount and/or in this date range.

    ⚠️ ONLY CODE-FORMATTED VALUES REACH THE FILTER. The amount is a Decimal and the dates
       are `date`s, so nothing a document said can become PostgREST filter syntax. Payer
       names, references and invoice numbers are compared in Python, never queried.
    """
    params: list[tuple[str, str]] = [
        ("select", RECEIPT_COLUMNS),
        ("organization_id", f"eq.{caller.organization_id}"),
        ("order", "receipt_date.desc"),
        ("limit", str(limit)),
    ]
    if amount is not None:
        params.append(("transaction_amount", f"eq.{format(amount, 'f')}"))
    if date_from is not None:
        params.append(("receipt_date", f"gte.{date_from.isoformat()}"))
    if date_to is not None:
        params.append(("receipt_date", f"lte.{date_to.isoformat()}"))
    rows = await sb.select("mfin", "receipt", params)
    receipts = [r for row in rows if (r := _receipt_from_row(row)) is not None and not r.is_void]
    if not receipts:
        return []
    customers = await read_customers(sb, [r.customer_id for r in receipts])
    applied = await read_applied_invoices(sb, [r.id for r in receipts])
    return [_with_customer_and_allocations(r, customers.get(r.customer_id), applied.get(r.id, [])) for r in receipts]
