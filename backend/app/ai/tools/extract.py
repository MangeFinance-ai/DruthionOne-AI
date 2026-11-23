"""
POST /ai/import/ap-bill/extract: read a supplier's bill the user uploaded, and hand back the
fields of a vendor invoice for the person to check and save themselves.

Nothing is written and nothing is looked up. The response is a proposal for the New bill
form: its keys are the ones mfin.fn_mfin_create_ap_invoice takes (vendorInvoiceNumber,
invoiceDate, dueDate, transactionCurrencyCode; per line description, quantity, unitPrice,
taxAmount), and the ids that function also needs — vendor, legal entity, book, period,
payment term, expense account — are deliberately absent. The model never produces an id
(rule 2), and the document cannot know them; the person picks them on the form.
"""

import re
from decimal import Decimal
from typing import Any

from pydantic import BaseModel, Field

from ..agents.catalog import RunContext
from ...core.registry_errors import FILE_CONSENT_REQUIRED, AgentError
from ..security.guardrails import untrusted_text
from .money import parse_document_amount
from ..security.rbac import Requirement
from .remittance import decode_upload, file_block, normalize_currency, parse_iso_date
from ..prompts.agent_prompts import AP_BILL_EXTRACT_SYSTEM as EXTRACT_SYSTEM, AP_BILL_EXTRACT_INSTRUCTION as EXTRACT_INSTRUCTION

# ⚠️ CREATE, NOT READ. Extraction reads no record, so READ would guard nothing; what it
#    produces is the start of a new vendor invoice, and fn_mfin_create_ap_invoice itself
#    demands CREATE on this interface. Offering the proposal to someone who cannot save it
#    would send their supplier's document to the model provider for no use.
BILL_CREATE = Requirement(("MFIN_MO_INVOICE",), "CREATE")


NOTICE = "These details were read from the file by AI. Check them against the document before you save the bill."
MAX_LINES = 50
MAX_LINE_CHECKS = 5
TOLERANCE = Decimal("0.01")


class ApBillLineOut(BaseModel):
    description: str | None = None
    quantity: str | None = Field(default=None, description="As printed.")
    unit_price: str | None = Field(default=None, description="As printed.")
    tax_amount: str | None = Field(default=None, description="The tax printed for this line, if any.")
    line_total: str | None = Field(default=None, description="The amount printed for this line.")


class ApBillOut(BaseModel):
    is_vendor_bill: bool
    vendor_name: str | None = Field(default=None, description="Who issued the bill, as printed.")
    vendor_invoice_number: str | None = None
    invoice_date: str | None = Field(default=None, description="YYYY-MM-DD, or null if ambiguous.")
    due_date: str | None = Field(default=None, description="YYYY-MM-DD, or null if not printed or ambiguous.")
    currency: str | None = None
    subtotal: str | None = Field(default=None, description="As printed.")
    tax_total: str | None = Field(default=None, description="As printed.")
    total: str | None = Field(default=None, description="As printed.")
    lines: list[ApBillLineOut] = Field(default_factory=list)


def plain(amount: Decimal | None) -> str | None:
    """A figure for a form field: digits and a point, never a float, never regrouped."""
    return None if amount is None else format(amount, "f")


# A minus (ASCII or typographic), an opening bracket, or CR: the ways a bill prints a credit.
_CREDIT = re.compile(r"[-−–—(]|\bCR\b", re.IGNORECASE)


def _check(code: str, message: str) -> dict[str, str]:
    return {"code": code, "message": message}


def _number(text: str | None, label: str, checks: list[dict[str, str]]) -> Decimal | None:
    """
    A printed figure as a Decimal, or None with a check that says it was not read.

    ⚠️ A CREDIT IS NOT READ AS A CHARGE. parse_document_amount drops the sign, so
       "-50.00" would arrive as a 50.00 cost. Anything printed with a minus, a bracket or
       CR is left for the person to enter; a wrong sign on a bill is worse than a blank.
    """
    shown = untrusted_text(text, 30)
    if shown is None:
        return None
    value = None if _CREDIT.search(shown) else parse_document_amount(shown, allow_zero=True)
    if value is None:
        checks.append(
            _check("AMOUNT_NOT_READ", f"{label} is printed as “{shown}”, which can't be read as a plain positive amount. Enter it yourself.")
        )
    return value


def _near(a: Decimal, b: Decimal) -> bool:
    return abs(a - b) <= TOLERANCE


def build_proposal(read: ApBillOut) -> dict[str, Any]:
    """
    The model's transcription, turned into a proposal by code: figures parsed, dates
    validated, and the arithmetic the document claims checked against itself. A check
    never corrects a value — it says what does not agree and leaves the decision to the person.
    """
    checks: list[dict[str, str]] = []

    invoice_number = untrusted_text(read.vendor_invoice_number, 60)
    if invoice_number is None:
        checks.append(_check("INVOICE_NUMBER_MISSING", "The file doesn't clearly show the vendor's invoice number. Enter it yourself."))

    invoice_date = parse_iso_date(read.invoice_date)
    if invoice_date is None:
        checks.append(_check("INVOICE_DATE_MISSING", "The invoice date is missing or ambiguous in the file. Enter it yourself."))
    due_date = parse_iso_date(read.due_date)
    if due_date is None:
        checks.append(
            _check("DUE_DATE_MISSING", "The file doesn't clearly show a due date. Enter it yourself; it isn't worked out from the payment terms.")
        )
    if invoice_date and due_date and due_date < invoice_date:
        checks.append(_check("DUE_BEFORE_INVOICE", "The due date in the file is before the invoice date."))

    currency = normalize_currency(read.currency)
    printed_currency = untrusted_text(read.currency, 10)
    if currency is None and printed_currency is not None:
        checks.append(
            _check("CURRENCY_NOT_READ", f"The file shows the currency as “{printed_currency}”, which isn't a currency code. Choose the currency yourself.")
        )

    subtotal = _number(read.subtotal, "The subtotal", checks)
    tax_total = _number(read.tax_total, "The tax total", checks)
    total = _number(read.total, "The total", checks)

    lines: list[dict[str, str | None]] = []
    amounts: list[Decimal | None] = []
    line_checks: list[dict[str, str]] = []
    for index, raw in enumerate(read.lines[:MAX_LINES], start=1):
        quantity = _number(raw.quantity, f"Line {index}'s quantity", line_checks)
        unit_price = _number(raw.unit_price, f"Line {index}'s unit price", line_checks)
        tax = _number(raw.tax_amount, f"Line {index}'s tax", line_checks)
        printed = _number(raw.line_total, f"Line {index}'s amount", line_checks)
        computed = quantity * unit_price if quantity is not None and unit_price is not None else None
        # A printed line amount may or may not include that line's tax; either is consistent.
        if computed is not None and printed is not None and not (_near(computed, printed) or _near(computed + (tax or 0), printed)):
            line_checks.append(
                _check("LINE_AMOUNT_MISMATCH", f"Line {index}: quantity × unit price is {plain(computed)}, but the file prints {plain(printed)}.")
            )
        amounts.append(printed if printed is not None else computed)
        lines.append(
            {
                "description": untrusted_text(raw.description),
                "quantity": plain(quantity),
                "unitPrice": plain(unit_price),
                "taxAmount": plain(tax),
                "lineTotal": plain(printed),
            }
        )
    checks += line_checks[:MAX_LINE_CHECKS]
    if len(line_checks) > MAX_LINE_CHECKS:
        checks.append(_check("MORE_LINE_CHECKS", f"{len(line_checks) - MAX_LINE_CHECKS} more lines have figures to check against the file."))
    if len(read.lines) > MAX_LINES:
        checks.append(_check("LINES_TRUNCATED", f"Only the first {MAX_LINES} lines were read. Add the rest yourself."))
    if not lines:
        checks.append(_check("NO_LINES", "No line items could be read from the file. Add at least one line."))

    if lines and all(a is not None for a in amounts):
        added = sum((a for a in amounts if a is not None), Decimal("0"))
        # Against the subtotal when one is printed; otherwise against the total, with or without tax.
        targets = [subtotal] if subtotal is not None else [t for t in (total, total - tax_total if total is not None and tax_total is not None else None) if t is not None]
        if targets and not any(_near(added, t) for t in targets):
            named = "subtotal" if subtotal is not None else "total"
            checks.append(
                _check("LINES_DO_NOT_ADD_UP", f"The line amounts add up to {plain(added)}, but the file prints a {named} of {plain(targets[0])}.")
            )
    if subtotal is not None and tax_total is not None and total is not None and not _near(subtotal + tax_total, total):
        checks.append(
            _check("TOTAL_MISMATCH", f"Subtotal plus tax is {plain(subtotal + tax_total)}, but the file prints a total of {plain(total)}.")
        )

    return {
        "status": "extracted",
        "bill": {
            # Text read from the file, for the person to match to a vendor on the form.
            # It is never used to look a vendor up.
            "vendorName": untrusted_text(read.vendor_name),
            "vendorInvoiceNumber": invoice_number,
            "invoiceDate": invoice_date.isoformat() if invoice_date else None,
            "dueDate": due_date.isoformat() if due_date else None,
            "transactionCurrencyCode": currency,
            "subtotal": plain(subtotal),
            "taxTotal": plain(tax_total),
            "total": plain(total),
            "lines": lines,
        },
        "checks": checks,
        "notice": NOTICE,
    }


async def extract_ap_bill(ctx: RunContext, *, media_type: str, data: str, consent: bool) -> dict[str, Any]:
    # ⚠️ CONSENT IS CHECKED HERE, NOT ONLY IN THE BROWSER, and before the file is decoded —
    #    the same order as remittance_match (decision D4: AI use is opt-in per file).
    if consent is not True:
        raise AgentError(FILE_CONSENT_REQUIRED, "file_consent_missing")
    upload = decode_upload(data, media_type, ctx.settings.max_file_bytes)
    ctx.audit.update(file_sha256=upload.sha256, file_bytes=len(upload.data), file_type=upload.media_type)

    reply = await ctx.model.parse(
        system=EXTRACT_SYSTEM,
        content=[file_block(upload), {"type": "text", "text": EXTRACT_INSTRUCTION}],
        output_type=ApBillOut,
        effort=ctx.settings.extract_effort,
    )
    ctx.audit.update(input_tokens=reply.input_tokens, output_tokens=reply.output_tokens, refused=reply.refused)
    read = reply.parsed
    if read is None or not read.is_vendor_bill:
        ctx.audit["read"] = "not_a_bill"
        return {
            "status": "not_a_bill",
            "message": "This file couldn't be read as a vendor bill or invoice.",
            "checks": [],
            "notice": "Check that it's the supplier's bill, then try again.",
        }

    proposal = build_proposal(read)
    ctx.audit.update(read="bill", lines=len(proposal["bill"]["lines"]), checks=len(proposal["checks"]))
    return proposal
