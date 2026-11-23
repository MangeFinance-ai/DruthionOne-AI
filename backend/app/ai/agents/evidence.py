"""Evidence labels both receipt agents attach to an answer. Built from database rows, never from model text."""

from ..tools.receipts import ReceiptFacts


def _receipt_evidence(receipt: ReceiptFacts) -> dict[str, str]:
    return {"label": f"Receipt {receipt.receipt_number}"}


def _unique(items: list[dict[str, str]]) -> list[dict[str, str]]:
    # The drawer keys evidence badges by label.
    seen: dict[str, dict[str, str]] = {}
    for item in items:
        seen.setdefault(item["label"], item)
    return list(seen.values())
