from decimal import Decimal

from app.ai.tools.drafting import DraftOut, draft_request, finalize, placeholder_values, problems
from app.ai.tools.receipts import AppliedInvoice, ReceiptFacts


def facts(**overrides) -> ReceiptFacts:
    base = dict(
        id="r-1",
        receipt_number="RCPT-2026-00004",
        receipt_date="2026-09-15",
        currency="USD",
        amount=Decimal("1013"),
        payment_method="WIRE",
        payment_reference="FT26091500881",
        status_code="POSTED",
        customer_id="c-1",
        customer_name="Red Bull Racing",
        contact_name="Jane Doe",
        billing_email="ap@redbull.example",
        applied_invoices=[AppliedInvoice("ARINV-2026-00003", Decimal("613"))],
        applied=Decimal("613"),
        unapplied=Decimal("400"),
    )
    base.update(overrides)
    return ReceiptFacts(**base)


GOOD = DraftOut(
    subject="Your receipt {{receipt_number}}",
    body="Dear {{contact_name}},\n\nThank you for your payment of {{amount}}. Receipt {{receipt_number}} is attached.\n\n"
    "{{invoices_settled}}\n\nBest regards,\n{{organization_name}}",
)


def test_a_clean_model_draft_is_filled_from_the_receipt_only() -> None:
    values = placeholder_values(facts(), "Acme Holdings")
    final, rejected = finalize(GOOD, values)
    assert rejected == []
    assert final.used_template is False
    assert final.subject == "Your receipt RCPT-2026-00004"
    assert "payment of 1,013.00 USD" in final.body
    assert "- ARINV-2026-00003: 613.00 USD" in final.body
    assert final.body.endswith("Acme Holdings")


def test_any_digit_the_model_writes_itself_rejects_the_draft() -> None:
    values = placeholder_values(facts(), "Acme Holdings")
    invented = DraftOut(subject=GOOD.subject, body=GOOD.body.replace("{{amount}}", "$1,013.00"))
    assert "digit_outside_placeholder" in problems(invented, set(values))
    # Non-Latin digits count too.
    devanagari = DraftOut(subject=GOOD.subject, body=GOOD.body + " ३ दिन")
    assert "digit_outside_placeholder" in problems(devanagari, set(values))

    final, rejected = finalize(invented, values)
    assert final.used_template is True and rejected
    assert "Thank you for your payment of 1,013.00 USD, received on 2026-09-15." in final.body


def test_a_placeholder_with_no_value_rejects_the_draft() -> None:
    values = placeholder_values(facts(unapplied=Decimal("0"), billing_email=None), None)
    assert "organization_name" not in values and "unapplied_amount" not in values
    assert "unavailable_placeholder" in problems(GOOD, set(values))


def test_receipt_number_and_amount_are_required_in_the_body() -> None:
    values = placeholder_values(facts(), "Acme")
    no_amount = DraftOut(subject="Receipt", body="Receipt {{receipt_number}} attached.")
    assert "missing_required_placeholder" in problems(no_amount, set(values))


def test_the_template_adapts_to_what_the_receipt_has() -> None:
    values = placeholder_values(
        facts(customer_name=None, contact_name=None, applied_invoices=[], applied=Decimal("0"), unapplied=Decimal("1013")), None
    )
    final, _ = finalize(None, values)
    assert final.body.startswith("Hello,")
    assert "applied to:" not in final.body
    assert "1,013.00 USD of this payment has not yet been applied" in final.body
    assert final.body.endswith("Kind regards")


def test_the_model_is_told_the_receipts_shape_never_its_values() -> None:
    receipt = facts()
    request = draft_request(sorted(placeholder_values(receipt, "Acme Holdings")), receipt, "Make it formal")
    for value in ("1013", "1,013", "613", "RCPT", "ARINV", "Red Bull", "Jane", "redbull", "FT2609", "2026", "Acme"):
        assert value not in request
    assert "Applied to: one invoice" in request
    assert "Make it formal" in request
