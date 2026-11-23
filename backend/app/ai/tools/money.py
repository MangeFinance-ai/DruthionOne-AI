"""
Exact money for this service. The model never computes a figure (rule 2): every amount a
user sees was read from a numeric(19,4) column, summed here with Decimal, or — for a figure
read out of an uploaded document — parsed here from the text the model transcribed.
"""

import re
from decimal import Decimal, InvalidOperation

CENTS = Decimal("0.01")


def parse_stored(value: object) -> Decimal | None:
    """A numeric(19,4) value as PostgREST serialises it (string or number). Never via float."""
    if value is None or isinstance(value, bool):
        return None
    try:
        amount = Decimal(str(value))
    except InvalidOperation:
        return None
    return amount if amount.is_finite() else None


def display(amount: Decimal, currency: str | None = None) -> str:
    """
    "1,013.00 USD". Two decimals when that loses nothing, otherwise every stored digit:
    the Receipts screen shows the exact value because people reconcile against it, and a
    customer-facing email must not round a figure the receipt itself does not round.
    """
    if amount == amount.quantize(CENTS):
        text = format(amount.quantize(CENTS), ",.2f")
    else:
        text = format(amount.normalize(), ",f")
    return f"{text} {currency}" if currency else text


def sum_active(allocations: list[tuple[str, Decimal]]) -> Decimal:
    """
    The applied total: ACTIVE allocation rows only.

    ⚠️ THE SAME RULE AS `sumActiveAllocations` in mfin-settlement-contracts.ts, which
       mirrors fn_mfin_recompute_*_invoice_settlement. A second rule here would let the
       email disagree with the Receipts screen it was drafted from.
    """
    return sum((amount for status, amount in allocations if status == "ACTIVE"), Decimal("0"))


def unapplied(status_code: str, amount: Decimal, applied: Decimal) -> Decimal:
    """`unappliedFor` in mfin-settlement-contracts.ts: a VOID receipt has nothing unapplied."""
    if status_code == "VOID":
        return Decimal("0")
    return amount - applied


_EUROPEAN = re.compile(r"\d{1,3}(?:\.\d{3})*,\d{1,2}")
_POINT_DECIMAL = re.compile(r"\d[\d,]*(?:\.\d{1,4})?")


def parse_document_amount(text: str | None, *, allow_zero: bool = False) -> Decimal | None:
    """
    An amount as printed on a document ("$1,013.00", "1.013,00 €", "₹1,23,456.50").

    ⚠️ AMBIGUOUS MEANS UNKNOWN. A shape this does not recognise returns None, and the
       caller searches without an amount rather than with a guessed one. "12,50" is read
       as twelve and a half (a comma followed by one or two digits is a decimal comma);
       "1,250" is twelve hundred and fifty.

    ⚠️ THE SIGN IS NOT READ. Everything but digits, "." and "," is dropped, so "-50.00" and
       "(50.00)" come back as 50. A payment total is never negative; a caller reading
       figures that can be (a bill's credit line) must refuse those itself first, as
       ap_bill does. `allow_zero` is for those figures too: a printed tax of 0.00 is a
       value, not a missing one.
    """
    if not text:
        return None
    cleaned = re.sub(r"[^\d.,]", "", text)
    if not cleaned:
        return None
    if _EUROPEAN.fullmatch(cleaned):
        cleaned = cleaned.replace(".", "").replace(",", ".")
    elif _POINT_DECIMAL.fullmatch(cleaned):
        cleaned = cleaned.replace(",", "")
    else:
        return None
    amount = parse_stored(cleaned)
    if amount is None or amount < 0 or (amount == 0 and not allow_zero):
        return None
    return amount
