from decimal import Decimal

import pytest

from app.ai.tools.money import display, parse_document_amount, parse_stored, sum_active, unapplied


def test_stored_amounts_are_exact_decimals_never_floats() -> None:
    assert parse_stored("1000000000000.0001") == Decimal("1000000000000.0001")
    assert parse_stored(None) is None
    assert parse_stored("NaN") is None
    assert parse_stored(True) is None


@pytest.mark.parametrize(
    ("amount", "currency", "expected"),
    [
        ("1013.0000", "USD", "1,013.00 USD"),
        ("1234.5678", "INR", "1,234.5678 INR"),  # never rounds a stored digit away
        ("0.5", None, "0.50"),
    ],
)
def test_display(amount: str, currency: str | None, expected: str) -> None:
    assert display(Decimal(amount), currency) == expected


def test_only_active_allocations_count_and_a_void_receipt_has_nothing_unapplied() -> None:
    applied = sum_active([("ACTIVE", Decimal("613")), ("REVERSED", Decimal("50"))])
    assert applied == Decimal("613")
    assert unapplied("POSTED", Decimal("1013"), applied) == Decimal("400")
    assert unapplied("VOID", Decimal("1013"), applied) == Decimal("0")


@pytest.mark.parametrize(
    ("printed", "expected"),
    [
        ("$1,013.00", "1013.00"),
        ("USD 1013", "1013"),
        ("₹1,23,456.50", "123456.50"),
        ("1.013,00 €", "1013.00"),
        ("12,50", "12.50"),
        ("1,250", "1250"),
        ("about a thousand", None),
        ("1.2.3", None),
        ("0.00", None),
        (None, None),
    ],
)
def test_document_amounts_parse_or_are_unknown(printed: str | None, expected: str | None) -> None:
    result = parse_document_amount(printed)
    assert result == (Decimal(expected) if expected else None)
