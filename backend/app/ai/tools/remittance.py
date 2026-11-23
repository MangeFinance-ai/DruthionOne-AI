import base64
import binascii
import hashlib
import re
from dataclasses import dataclass
from datetime import date
from decimal import Decimal

from pydantic import BaseModel, Field

from ...core.registry_errors import FILE_TOO_LARGE, FILE_TYPE_NOT_ALLOWED, AgentError
from .money import display
from .receipts import ReceiptFacts
from ..prompts.agent_prompts import REMITTANCE_EXTRACT_SYSTEM as EXTRACT_SYSTEM, REMITTANCE_EXTRACT_INSTRUCTION as EXTRACT_INSTRUCTION


class RemittanceOut(BaseModel):
    is_payment_document: bool
    payer_name: str | None = Field(default=None, description="Who paid, as printed.")
    amount: str | None = Field(default=None, description="The payment total, as printed.")
    currency: str | None = None
    payment_date: str | None = Field(default=None, description="YYYY-MM-DD, or null if ambiguous.")
    payment_reference: str | None = None
    invoice_numbers: list[str] = Field(default_factory=list)


# Magic numbers, not the declared type: a file is what its bytes say it is.
_SIGNATURES: tuple[tuple[bytes, str], ...] = (
    (b"%PDF-", "application/pdf"),
    (b"\x89PNG\r\n\x1a\n", "image/png"),
    (b"\xff\xd8\xff", "image/jpeg"),
)


@dataclass(frozen=True)
class UploadedFile:
    data: bytes
    media_type: str
    sha256: str


def sniff(data: bytes) -> str | None:
    for signature, media_type in _SIGNATURES:
        if data.startswith(signature):
            return media_type
    if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "image/webp"
    return None


def decode_upload(encoded: str, declared_type: str, max_bytes: int) -> UploadedFile:
    """
    The uploaded file, checked. Size first (from the base64 length, before decoding), then
    content: the bytes must be a PDF, PNG, JPEG or WebP AND match the type the browser declared.

    ⚠️ HELD IN MEMORY FOR THIS REQUEST ONLY. Nothing here writes the file anywhere; the
       audit line records its SHA-256 and size, never its content (rule 7, decision D4).
    """
    if len(encoded) > (max_bytes * 4) // 3 + 8:
        raise AgentError(FILE_TOO_LARGE, "file_too_large")
    try:
        data = base64.b64decode(encoded, validate=True)
    except (binascii.Error, ValueError) as exc:
        raise AgentError(FILE_TYPE_NOT_ALLOWED, "file_not_base64") from exc
    if not data:
        raise AgentError(FILE_TYPE_NOT_ALLOWED, "file_empty")
    if len(data) > max_bytes:
        raise AgentError(FILE_TOO_LARGE, "file_too_large")
    media_type = sniff(data)
    if media_type is None or media_type != declared_type:
        raise AgentError(FILE_TYPE_NOT_ALLOWED, "file_type_mismatch")
    return UploadedFile(data=data, media_type=media_type, sha256=hashlib.sha256(data).hexdigest())


def file_block(upload: UploadedFile) -> dict:
    encoded = base64.b64encode(upload.data).decode("ascii")
    if upload.media_type == "application/pdf":
        return {"type": "document", "source": {"type": "base64", "media_type": upload.media_type, "data": encoded}}
    return {"type": "image", "source": {"type": "base64", "media_type": upload.media_type, "data": encoded}}


# ── Matching: deterministic, documented, and the only thing that ranks a receipt ──

_NAME_NOISE = frozenset({"ltd", "llc", "inc", "pvt", "private", "limited", "the", "and", "corp", "company", "gmbh", "plc"})


def normalize_reference(value: str | None) -> str:
    return re.sub(r"[^A-Z0-9]", "", (value or "").upper())


def parse_iso_date(value: str | None) -> date | None:
    if not value or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", value.strip()):
        return None
    try:
        return date.fromisoformat(value.strip())
    except ValueError:
        return None


def normalize_currency(value: str | None) -> str | None:
    code = (value or "").strip().upper()
    return code if re.fullmatch(r"[A-Z]{3}", code) else None


def _name_tokens(name: str | None) -> set[str]:
    return {t for t in re.findall(r"[a-z0-9]{3,}", (name or "").lower()) if t not in _NAME_NOISE}


def names_match(payer: str | None, customer: str | None) -> bool:
    a, b = _name_tokens(payer), _name_tokens(customer)
    return bool(a and b) and len(a & b) / min(len(a), len(b)) >= 0.5


@dataclass(frozen=True)
class Candidate:
    receipt: ReceiptFacts
    score: int
    reasons: list[str]

    @property
    def confidence(self) -> str:
        return "High" if self.score >= 8 else "Medium" if self.score >= 5 else "Low"


MIN_SCORE = 3
MAX_CANDIDATES = 5


def score(
    receipt: ReceiptFacts,
    *,
    amount: Decimal | None,
    currency: str | None,
    paid_on: date | None,
    reference: str | None,
    payer: str | None,
    invoice_numbers: list[str],
) -> Candidate:
    """
    How well one recorded receipt fits what the document says. The weights are the rule:

      amount equal +3 · currency equal +1, different −3 · reference equal +3, or one
      contains the other (6+ characters) +2 · same date +2, within 3 days +1 · applied to
      an invoice the document names +2 · customer name matches the payer +1

    High ≥ 8, Medium ≥ 5, otherwise Low; below 3 the receipt is not offered at all.
    """
    points = 0
    reasons: list[str] = []
    if amount is not None and receipt.amount == amount:
        points += 3
        reasons.append(f"Amount matches: {display(receipt.amount, receipt.currency)}")
    if currency and receipt.currency:
        if currency == receipt.currency:
            points += 1
        else:
            points -= 3
            reasons.append(f"Currency differs: the file shows {currency}, the receipt is in {receipt.currency}")
    ref_doc, ref_rec = normalize_reference(reference), normalize_reference(receipt.payment_reference)
    if ref_doc and ref_rec:
        if ref_doc == ref_rec:
            points += 3
            reasons.append("Payment reference matches")
        elif min(len(ref_doc), len(ref_rec)) >= 6 and (ref_doc in ref_rec or ref_rec in ref_doc):
            points += 2
            reasons.append("Payment reference partly matches")
    received = parse_iso_date(receipt.receipt_date)
    if paid_on and received:
        gap = abs((received - paid_on).days)
        if gap == 0:
            points += 2
            reasons.append("Same date")
        elif gap <= 3:
            points += 1
            reasons.append(f"Dates are {gap} day{'s' if gap > 1 else ''} apart")
    named = {normalize_reference(n) for n in invoice_numbers if normalize_reference(n)}
    hits = sorted(a.invoice_number for a in receipt.applied_invoices if a.invoice_number and normalize_reference(a.invoice_number) in named)
    if hits:
        points += 2
        reasons.append(f"Applied to {', '.join(hits[:3])}, which the file mentions")
    if names_match(payer, receipt.customer_name):
        points += 1
        reasons.append("Customer name matches the payer")
    return Candidate(receipt=receipt, score=points, reasons=reasons)


def rank(candidates: list[Candidate]) -> list[Candidate]:
    """Highest score first; among equals, the newest receipt first."""
    offered = [c for c in candidates if c.score >= MIN_SCORE]
    offered.sort(key=lambda c: c.receipt.receipt_date, reverse=True)
    offered.sort(key=lambda c: c.score, reverse=True)  # stable: keeps the date order within a score
    return offered[:MAX_CANDIDATES]
