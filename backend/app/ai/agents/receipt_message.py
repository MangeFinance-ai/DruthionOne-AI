"""
receipt_message — the "Draft receipt email" button on Money In → Receipts.
Needs READ on MFIN_MI_RECEIPT (catalog.py). Reads the posted receipt; the model writes the
wording with placeholders; code fills in every figure (tools/drafting.py).
"""

from typing import TYPE_CHECKING

from ...core.registry_errors import NO_EVIDENCE, AgentError
from ..tools.drafting import DRAFT_SYSTEM, DraftOut, draft_request, finalize, placeholder_values
from ..tools.money import display
from ..tools.receipts import ReceiptFacts, load_receipt
from .evidence import _receipt_evidence, _unique

if TYPE_CHECKING:
    from .catalog import AgentResult, RunContext, RunInput


async def run_receipt_message(ctx: "RunContext", run: "RunInput") -> "AgentResult":
    receipt = await load_receipt(ctx.sb, ctx.caller, run.record_ref or "")
    if receipt is None:
        raise AgentError(NO_EVIDENCE, "receipt_not_readable")
    ctx.audit["record"] = receipt.id
    evidence = _unique(
        [_receipt_evidence(receipt)]
        + [{"label": f"Invoice {a.invoice_number}"} for a in receipt.applied_invoices if a.invoice_number]
    )

    if receipt.is_void:
        return {
            "summary": f"Receipt {receipt.receipt_number} is void, so there is no receipt to send the customer.",
            "facts": [],
            "evidence": evidence,
        }

    values = placeholder_values(receipt, ctx.caller.organization_name)
    reply = await ctx.model.parse(
        system=DRAFT_SYSTEM,
        content=[{"type": "text", "text": draft_request(sorted(values), receipt, run.question.strip())}],
        output_type=DraftOut,
        effort=ctx.settings.draft_effort,
    )
    ctx.audit.update(input_tokens=reply.input_tokens, output_tokens=reply.output_tokens, refused=reply.refused)
    draft, rejected = finalize(reply.parsed, values)
    ctx.audit["draft_rejected"] = rejected

    facts = [_received_fact(receipt)]
    facts += [
        f"Applied to invoice {a.invoice_number or 'Not available'}: {display(a.amount, receipt.currency)}."
        for a in receipt.applied_invoices[:8]
    ]
    if len(receipt.applied_invoices) > 8:
        facts.append(f"Applied to {len(receipt.applied_invoices) - 8} more invoices.")
    if receipt.unapplied > 0:
        facts.append(f"Not yet applied to an invoice: {display(receipt.unapplied, receipt.currency)}.")

    caveats: list[str] = []
    if receipt.billing_email:
        recipient = receipt.contact_name or receipt.customer_name
        to = f"{recipient} <{receipt.billing_email}>" if recipient else receipt.billing_email
        facts.append(f"Send to: {to}, the customer's billing email.")
    else:
        caveats.append("The customer has no billing email on file, or you can't view it, so add the recipient yourself.")
    if draft.used_template:
        caveats.append(
            "The AI's wording didn't pass the check that every figure comes from the receipt, so the standard wording is shown instead."
        )

    customer = receipt.customer_name or "the customer"
    result: AgentResult = {
        "summary": (
            f"Draft email for receipt {receipt.receipt_number}. Attach the printed receipt (Print, then Save as PDF) "
            "and send it from your own email. Nothing is sent from here."
        ),
        "facts": list(dict.fromkeys(facts)),  # the drawer keys facts by their text
        "evidence": evidence,
        "draft": {
            "title": f"Email to {customer}",
            "body": f"Subject: {draft.subject}\n\n{draft.body}",
            "fields": [{"label": "Subject", "value": draft.subject}]
            + ([{"label": "To", "value": receipt.billing_email}] if receipt.billing_email else []),
        },
    }
    if caveats:
        result["uncertainty"] = " ".join(caveats)
    return result


def _received_fact(receipt: ReceiptFacts) -> str:
    text = f"Received {display(receipt.amount, receipt.currency)} on {receipt.receipt_date}"
    if receipt.payment_method:
        text += f" by {receipt.payment_method}"
    if receipt.payment_reference:
        text += f", reference {receipt.payment_reference}"
    return text + "."
