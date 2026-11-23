import re
from dataclasses import dataclass

from pydantic import BaseModel, Field

from ..security.guardrails import as_data, has_link
from .money import display
from .receipts import ReceiptFacts
from ..prompts.agent_prompts import RECEIPT_EMAIL_DRAFT_SYSTEM as DRAFT_SYSTEM


PLACEHOLDER = re.compile(r"\{\{\s*([a-z_]+)\s*\}\}")
ANY_DIGIT = re.compile(r"\d")  # Unicode-aware: also catches non-Latin digits
MAX_LISTED_INVOICES = 20


class DraftOut(BaseModel):
    subject: str = Field(description="The email subject line, with placeholders.")
    body: str = Field(description="The email body, with placeholders.")


@dataclass(frozen=True)
class FinalDraft:
    subject: str
    body: str
    used_template: bool


def placeholder_values(facts: ReceiptFacts, organization_name: str | None) -> dict[str, str]:
    """Every value a placeholder can take, from the receipt alone. Absent facts have no placeholder."""
    values: dict[str, str] = {
        "receipt_number": facts.receipt_number,
        "received_date": facts.receipt_date,  # ISO: the same in every language the email may be in
        "amount": display(facts.amount, facts.currency),
    }
    if facts.customer_name:
        values["customer_name"] = facts.customer_name
    if facts.contact_name or facts.customer_name:
        values["contact_name"] = facts.contact_name or facts.customer_name or ""
    if organization_name:
        values["organization_name"] = organization_name
    if facts.payment_method:
        values["payment_method"] = facts.payment_method
    if facts.payment_reference:
        values["payment_reference"] = facts.payment_reference
    if facts.applied_invoices:
        lines = [
            f"- {a.invoice_number or 'Not available'}: {display(a.amount, facts.currency)}"
            for a in facts.applied_invoices[:MAX_LISTED_INVOICES]
        ]
        if len(facts.applied_invoices) > MAX_LISTED_INVOICES:
            lines.append(f"- and {len(facts.applied_invoices) - MAX_LISTED_INVOICES} more")
        values["invoices_settled"] = "\n".join(lines)
        values["applied_amount"] = display(facts.applied, facts.currency)
    if facts.unapplied > 0:
        values["unapplied_amount"] = display(facts.unapplied, facts.currency)
    return values


def draft_request(available: list[str], facts: ReceiptFacts, instructions: str) -> str:
    """
    The per-request message: which placeholders exist and what SHAPE the receipt has.

    ⚠️ SHAPE, NOT VALUES. No amount, name, number or date of this receipt is sent to the
       model provider — "applied to several invoices, some cash still unapplied" is enough
       to write the email, and the values are filled in afterwards by `fill`. The only
       free text is the user's own instructions.
    """
    count = len(facts.applied_invoices)
    applied = "none" if count == 0 else "one invoice" if count == 1 else "several invoices"
    lines = [
        "<receipt_shape>",
        f"Available placeholders: {', '.join('{{' + name + '}}' for name in available)}",
        f"Applied to: {applied}",
        f"Fully applied: {'yes' if count and facts.unapplied <= 0 else 'no'}",
        f"Some of the payment is not yet applied to an invoice: {'yes' if facts.unapplied > 0 else 'no'}",
        "</receipt_shape>",
        "<user_instructions>",
        # as_data: the instructions cannot close this block and continue as something else.
        as_data(instructions) or "Draft a thank-you email for this receipt.",
        "</user_instructions>",
    ]
    return "\n".join(lines)


def problems(draft: DraftOut, available: set[str]) -> list[str]:
    """Why a model draft can't be used. Empty means it passes. Reasons are for the audit log."""
    found: list[str] = []
    for part in (draft.subject, draft.body):
        names = set(PLACEHOLDER.findall(part))
        if names - available:
            found.append("unavailable_placeholder")
        stripped = PLACEHOLDER.sub("", part)
        if "{{" in stripped or "}}" in stripped:
            found.append("malformed_placeholder")
        if ANY_DIGIT.search(stripped):
            found.append("digit_outside_placeholder")
        # ⚠️ NOR AN ADDRESS. A digit check alone lets a steered model write "pay at
        #    secure-billing.example" into a customer email with no digit in it. The only
        #    addresses a draft may carry are the record's own, through a placeholder.
        if has_link(stripped):
            found.append("link_outside_placeholder")
    body_names = set(PLACEHOLDER.findall(draft.body))
    if not {"receipt_number", "amount"} <= body_names:
        found.append("missing_required_placeholder")
    if not draft.subject.strip() or len(draft.subject) > 200 or not draft.body.strip() or len(draft.body) > 4000:
        found.append("length")
    return sorted(set(found))


def fill(text: str, values: dict[str, str]) -> str:
    return PLACEHOLDER.sub(lambda m: values[m.group(1)], text)


def template(values: dict[str, str]) -> DraftOut:
    """The deterministic fallback, used whenever a model draft fails `problems`. English only."""
    greeting = "Dear {{contact_name}}," if "contact_name" in values else "Hello,"
    paragraphs = [
        greeting,
        "Thank you for your payment of {{amount}}, received on {{received_date}}. "
        "Please find receipt {{receipt_number}} attached.",
    ]
    if "invoices_settled" in values:
        paragraphs.append("It has been applied to:\n{{invoices_settled}}")
    if "unapplied_amount" in values:
        paragraphs.append("{{unapplied_amount}} of this payment has not yet been applied to an invoice.")
    paragraphs.append("Kind regards,\n{{organization_name}}" if "organization_name" in values else "Kind regards")
    return DraftOut(subject="Receipt {{receipt_number}} for your payment", body="\n\n".join(paragraphs))


def finalize(model_draft: DraftOut | None, values: dict[str, str]) -> tuple[FinalDraft, list[str]]:
    """
    The draft the user sees, and the reasons a model draft was rejected (if it was).

    ⚠️ EVERY FIGURE IN THE RESULT CAME FROM THE RECEIPT. A model draft is used only if it
       contains no digit outside a placeholder and no placeholder that has no value; then
       `fill` substitutes the receipt's own values. Anything else falls back to `template`.
    """
    available = set(values)
    rejected = ["no_model_draft"] if model_draft is None else problems(model_draft, available)
    chosen = model_draft if model_draft is not None and not rejected else template(values)
    final = FinalDraft(
        subject=fill(chosen.subject, values).strip(),
        body=fill(chosen.body, values).strip(),
        used_template=bool(rejected),
    )
    return final, rejected
