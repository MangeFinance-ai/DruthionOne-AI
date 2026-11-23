import base64
from datetime import date
from decimal import Decimal

import pytest

from app.core.registry_errors import AgentError
from app.ai.tools.receipts import AppliedInvoice, ReceiptFacts
from app.ai.tools.remittance import decode_upload, names_match, rank, score, sniff

PDF = b"%PDF-1.7\n1 0 obj\n<<>>\nendobj\n"
PNG = b"\x89PNG\r\n\x1a\n" + b"\x00" * 16


def b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


def test_file_type_comes_from_the_bytes_and_must_match_the_declared_type() -> None:
    assert sniff(PDF) == "application/pdf"
    assert sniff(PNG) == "image/png"
    assert sniff(b"RIFF\x00\x00\x00\x00WEBPVP8 ") == "image/webp"
    assert sniff(b"MZ\x90\x00") is None

    assert decode_upload(b64(PDF), "application/pdf", 1024).media_type == "application/pdf"
    with pytest.raises(AgentError) as mismatch:
        decode_upload(b64(PNG), "application/pdf", 1024)
    assert mismatch.value.error.code == "MFIN-7002"
    with pytest.raises(AgentError) as html:
        decode_upload(b64(b"<html><script>"), "application/pdf", 1024)
    assert html.value.error.code == "MFIN-7002"
    with pytest.raises(AgentError) as garbage:
        decode_upload("not base64!!", "application/pdf", 1024)
    assert garbage.value.error.code == "MFIN-7002"


def test_oversized_files_are_refused_before_decoding() -> None:
    with pytest.raises(AgentError) as big:
        decode_upload(b64(PDF + b"x" * 2000), "application/pdf", 1024)
    assert big.value.error.code == "MFIN-7001"


def test_the_upload_is_identified_by_its_hash() -> None:
    upload = decode_upload(b64(PDF), "application/pdf", 1024)
    assert len(upload.sha256) == 64


def receipt(**overrides) -> ReceiptFacts:
    base = dict(
        id="r-1", receipt_number="RCPT-1", receipt_date="2026-09-15", currency="USD", amount=Decimal("1013"),
        payment_method="WIRE", payment_reference="FT26091500881", status_code="POSTED", customer_id="c-1",
        customer_name="Red Bull Racing Ltd", applied_invoices=[AppliedInvoice("ARINV-2026-00003", Decimal("613"))],
    )
    base.update(overrides)
    return ReceiptFacts(**base)


def test_scoring_rewards_independent_agreement_and_explains_each_point() -> None:
    strong = score(
        receipt(), amount=Decimal("1013"), currency="USD", paid_on=date(2026, 9, 15),
        reference="FT 2609 1500 881", payer="RED BULL RACING", invoice_numbers=["arinv-2026-00003"],
    )
    assert strong.score == 3 + 1 + 3 + 2 + 2 + 1
    assert strong.confidence == "High"
    assert "Payment reference matches" in strong.reasons
    assert "Applied to ARINV-2026-00003, which the file mentions" in strong.reasons

    amount_only = score(receipt(), amount=Decimal("1013"), currency=None, paid_on=None, reference=None, payer=None, invoice_numbers=[])
    assert amount_only.score == 3 and amount_only.confidence == "Low"

    wrong_currency = score(receipt(), amount=Decimal("1013"), currency="EUR", paid_on=None, reference=None, payer=None, invoice_numbers=[])
    assert wrong_currency.score == 0
    assert rank([wrong_currency]) == []  # below the floor: not offered at all


def test_rank_orders_by_score_then_newest() -> None:
    older = score(receipt(id="a", receipt_date="2026-09-01"), amount=Decimal("1013"), currency=None, paid_on=None, reference=None, payer=None, invoice_numbers=[])
    newer = score(receipt(id="b", receipt_date="2026-09-20"), amount=Decimal("1013"), currency=None, paid_on=None, reference=None, payer=None, invoice_numbers=[])
    best = score(receipt(id="c"), amount=Decimal("1013"), currency="USD", paid_on=date(2026, 9, 15), reference=None, payer=None, invoice_numbers=[])
    assert [c.receipt.id for c in rank([older, newer, best])] == ["c", "b", "a"]


def test_names_match_ignores_legal_suffixes_and_case() -> None:
    assert names_match("RED BULL RACING", "Red Bull Racing Ltd")
    assert not names_match("Acme Corp", "Red Bull Racing Ltd")
    assert not names_match(None, "Red Bull Racing")
