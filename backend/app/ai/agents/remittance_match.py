"""
remittance_match — the "Match a remittance" button on Money In → Receipts.
Needs READ on MFIN_MI_RECEIPT (catalog.py), and consent for the one file. The model
transcribes the document; code parses the amount, searches and scores (tools/remittance.py).
"""

from datetime import timedelta
from typing import TYPE_CHECKING

from ...core.registry_errors import FILE_CONSENT_REQUIRED, FILE_REQUIRED, AgentError
from ..security.guardrails import untrusted_text
from ..tools.money import display, parse_document_amount
from ..tools.receipts import search_receipts
from ..tools.remittance import (
    EXTRACT_INSTRUCTION,
    EXTRACT_SYSTEM,
    RemittanceOut,
    decode_upload,
    file_block,
    normalize_currency,
    parse_iso_date,
    rank,
    score,
)
from .evidence import _receipt_evidence, _unique

if TYPE_CHECKING:
    from .catalog import AgentResult, RunContext, RunInput


async def run_remittance_match(ctx: "RunContext", run: "RunInput") -> "AgentResult":
    if not run.file_data or not run.file_media_type:
        raise AgentError(FILE_REQUIRED, "file_missing")
    # ⚠️ CONSENT IS CHECKED HERE, NOT ONLY IN THE BROWSER. The checkbox is per file and
    #    resets when the file changes (AIFileConsent); a request without it is refused
    #    before the file is even decoded, so a bypassed UI still sends nothing anywhere.
    if run.file_consent is not True:
        raise AgentError(FILE_CONSENT_REQUIRED, "file_consent_missing")
    upload = decode_upload(run.file_data, run.file_media_type, ctx.settings.max_file_bytes)
    ctx.audit.update(file_sha256=upload.sha256, file_bytes=len(upload.data), file_type=upload.media_type)

    reply = await ctx.model.parse(
        system=EXTRACT_SYSTEM,
        content=[file_block(upload), {"type": "text", "text": EXTRACT_INSTRUCTION}],
        output_type=RemittanceOut,
        effort=ctx.settings.extract_effort,
    )
    ctx.audit.update(input_tokens=reply.input_tokens, output_tokens=reply.output_tokens, refused=reply.refused)
    read = reply.parsed
    if read is None or not read.is_payment_document:
        return {
            "summary": "This file couldn't be read as a payment or remittance document.",
            "facts": [],
            "evidence": [],
            "uncertainty": "Check that it's the customer's remittance advice or payment confirmation, then try again.",
        }

    amount = parse_document_amount(read.amount)
    paid_on = parse_iso_date(read.payment_date)
    currency = normalize_currency(read.currency)
    read_facts = _read_facts(read)
    caveat = "These details were read from the file by AI. Check them against the document before relying on a match."

    if amount is None and paid_on is None:
        return {
            "summary": "The file doesn't show a payment amount or date to search by.",
            "facts": read_facts,
            "evidence": [],
            "uncertainty": caveat,
        }

    if amount is not None:
        window = timedelta(days=30)
        found = await search_receipts(
            ctx.sb, ctx.caller, amount=amount,
            date_from=paid_on - window if paid_on else None, date_to=paid_on + window if paid_on else None,
        )
    else:
        window = timedelta(days=3)
        found = await search_receipts(ctx.sb, ctx.caller, amount=None, date_from=paid_on - window, date_to=paid_on + window)

    ranked = rank(
        [
            score(
                r, amount=amount, currency=currency, paid_on=paid_on, reference=read.payment_reference,
                payer=read.payer_name, invoice_numbers=read.invoice_numbers,
            )
            for r in found
        ]
    )
    ctx.audit.update(searched=len(found), offered=len(ranked))
    if not ranked:
        return {
            "summary": (
                "No recorded receipt matches this remittance. If the payment hasn't been recorded yet, "
                "record it on Money In → Payment."
            ),
            "facts": read_facts,
            "evidence": [],
            "uncertainty": caveat,
        }

    top = ranked[0].score
    tied = len(ranked) > 1 and ranked[1].score == top
    suggestions = [
        {
            "id": c.receipt.id,
            "title": " · ".join(
                [
                    c.receipt.receipt_number,
                    c.receipt.customer_name or "Customer not available",
                    display(c.receipt.amount, c.receipt.currency),
                    c.receipt.receipt_date,
                ]
            ),
            **({"detail": f"Reference {c.receipt.payment_reference}"} if c.receipt.payment_reference else {}),
            "confidence": c.confidence,
            **({"ambiguous": True} if tied and c.score == top else {}),
            "reasons": c.reasons,
        }
        for c in ranked
    ]
    summary = (
        "Found one recorded receipt that may match this remittance."
        if len(ranked) == 1
        else f"Found {len(ranked)} recorded receipts that may match this remittance."
    )
    return {
        "summary": summary + " Open one to check it and draft the customer email.",
        "facts": read_facts,
        "evidence": _unique([_receipt_evidence(c.receipt) for c in ranked]),
        "suggestions": suggestions,
        "uncertainty": caveat,
    }


def _read_facts(read: RemittanceOut) -> list[str]:
    """What the model transcribed, labelled as coming from the file. Untrusted text, shown as text."""
    # Cleaned first, tested second: a value that is only hidden characters is no value.
    amount, currency = untrusted_text(read.amount, 40), untrusted_text(read.currency, 10)
    paid_on, payer = untrusted_text(read.payment_date, 20), untrusted_text(read.payer_name, 120)
    reference = untrusted_text(read.payment_reference, 60)
    payment = "The file shows a payment"
    if amount:
        payment += f" of {amount}"
        if currency:
            payment += f" {currency}"
    if paid_on:
        payment += f" dated {paid_on}"
    if payer:
        payment += f" from {payer}"
    facts = [payment + "."]
    if reference:
        facts.append(f"Payment reference in the file: {reference}.")
    numbers = [n for n in (untrusted_text(n, 40) for n in read.invoice_numbers[:10]) if n]
    if numbers:
        facts.append(f"Invoices mentioned in the file: {', '.join(numbers)}.")
    return facts
