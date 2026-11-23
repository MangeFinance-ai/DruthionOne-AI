import base64
import json
from typing import Any

import httpx
import pytest

from app.ai.tools.drafting import DraftOut
from app.main import create_app
from app.ai.tools.remittance import RemittanceOut

from tests.fakes import (
    OTHER_ORG_RECEIPT_ID,
    RECEIPT_ID,
    RECEIPT_ID_2,
    FakeModel,
    receipt_row,
    settings,
    supabase_transport,
    USER_TOKEN,
    verifier,
)

AUTH = {"Authorization": f"Bearer {USER_TOKEN}"}
PDF = b"%PDF-1.7\n% a remittance\n"

GOOD_DRAFT = DraftOut(
    subject="Receipt {{receipt_number}}",
    body="Dear {{contact_name}},\n\nThank you for your payment of {{amount}}. Receipt {{receipt_number}} is attached.\n\nKind regards,\n{{organization_name}}",
)


def message_body(record_ref: str = RECEIPT_ID, question: str = "Draft a thank-you email") -> dict[str, Any]:
    return {"context": {"screenCode": "MFIN_MI_RECEIPT", "recordRef": record_ref, "recordLabel": "RCPT · x"}, "question": question}


def remittance_body(*, data: bytes = PDF, media_type: str = "application/pdf", consent: bool = True) -> dict[str, Any]:
    return {
        "context": {"screenCode": "MFIN_MI_RECEIPT"},
        "question": "Find the receipt",
        "file": {"mediaType": media_type, "data": base64.b64encode(data).decode()},
        "fileConsent": consent,
    }


async def post(agent: str, body: dict[str, Any], *, model: FakeModel | None = None, transport=None, headers=AUTH, **overrides):
    model = model if model is not None else FakeModel(GOOD_DRAFT)
    http = httpx.AsyncClient(transport=transport or supabase_transport())
    asgi = create_app(settings(**overrides), model=model, http=http, jwt_verifier=verifier())
    async with asgi.router.lifespan_context(asgi):
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
            return await client.post(f"/ai/agents/{agent}/run", json=body, headers=headers), model


def registered(response: httpx.Response) -> str:
    error = response.json()["error"]
    assert error["message"].startswith(f"[{error['hint']}] ")  # the shape parseAppError reads
    return error["hint"]


# ── receipt_message ──────────────────────────────────────────────────────────────────────


async def test_the_draft_carries_the_receipts_own_figures_and_the_customer_contact() -> None:
    response, model = await post("receipt_message", message_body())
    assert response.status_code == 200
    result = response.json()
    body = result["draft"]["body"]
    assert body.startswith("Subject: Receipt RCPT-2026-00004\n\nDear Jane Doe,")
    assert "payment of 1,013.00 USD" in body and body.endswith("Acme Holdings")
    assert "Received 1,013.00 USD on 2026-09-15 by WIRE, reference FT26091500881." in result["facts"]
    # Only the ACTIVE allocation counts: 1013 − 613 = 400 unapplied (the REVERSED 50 does not).
    assert "Applied to invoice ARINV-2026-00003: 613.00 USD." in result["facts"]
    assert "Not yet applied to an invoice: 400.00 USD." in result["facts"]
    assert "Send to: Jane Doe <ap@redbull.example>, the customer's billing email." in result["facts"]
    assert {"label": "Receipt RCPT-2026-00004"} in result["evidence"]
    assert "Nothing is sent from here" in result["summary"]
    assert model.calls[0]["effort"] == "low"


async def test_no_figure_name_or_number_of_the_receipt_is_sent_to_the_model() -> None:
    _, model = await post("receipt_message", message_body(question="Please keep it short"))
    sent = json.dumps(model.calls[0]["content"]) + model.calls[0]["system"]
    for value in ("1013", "1,013", "613", "400", "RCPT-2026", "ARINV", "Red Bull", "Jane", "redbull", "FT2609", "2026-09", "Acme"):
        assert value not in sent, value
    assert "Please keep it short" in sent


async def test_a_model_draft_with_an_invented_figure_falls_back_to_the_template_and_says_so() -> None:
    invented = DraftOut(subject="Receipt {{receipt_number}}", body="Thanks for the $1,013 ({{amount}}), receipt {{receipt_number}}.")
    response, _ = await post("receipt_message", message_body(), model=FakeModel(invented))
    result = response.json()
    assert "Thank you for your payment of 1,013.00 USD, received on 2026-09-15." in result["draft"]["body"]
    assert "standard wording is shown instead" in result["uncertainty"]


async def test_a_refusal_still_produces_the_template_draft() -> None:
    response, _ = await post("receipt_message", message_body(), model=FakeModel(None, refused=True))
    assert response.status_code == 200
    assert "Please find receipt RCPT-2026-00004 attached." in response.json()["draft"]["body"]


async def test_a_void_receipt_gets_no_draft_and_no_model_call() -> None:
    tables = {"receipt": [receipt_row(status_code="VOID")], "receipt_allocation": [], "ar_invoice": [], "customer": []}
    response, model = await post("receipt_message", message_body(), transport=supabase_transport(tables=tables))
    assert response.status_code == 200
    assert "is void" in response.json()["summary"] and "draft" not in response.json()
    assert model.calls == []


async def test_another_organizations_receipt_is_no_evidence_and_never_reaches_the_model() -> None:
    response, model = await post("receipt_message", message_body(record_ref=OTHER_ORG_RECEIPT_ID))
    assert response.status_code == 404
    assert registered(response) == "MFIN-8005"
    assert model.calls == []


@pytest.mark.parametrize("record_ref", ["not-a-uuid", "eq.x,or=(id.neq.0)", ""])
async def test_a_malformed_record_reference_reads_nothing(record_ref: str) -> None:
    seen: list[httpx.Request] = []
    response, _ = await post("receipt_message", message_body(record_ref=record_ref), transport=supabase_transport(seen=seen))
    assert registered(response) == "MFIN-8005"
    assert not any(r.url.path.endswith("/receipt") for r in seen)


async def test_a_user_without_receipts_read_is_refused_before_any_read_or_model_call() -> None:
    seen: list[httpx.Request] = []
    transport = supabase_transport(privileges=lambda codes, privilege: False, seen=seen)
    response, model = await post("receipt_message", message_body(), transport=transport)
    assert response.status_code == 403 and registered(response) == "MFIN-8001"
    assert model.calls == []
    assert not any(r.url.path.endswith("/receipt") for r in seen)


async def test_a_failed_privilege_check_denies() -> None:
    response, model = await post("receipt_message", message_body(), transport=supabase_transport(privileges=lambda c, p: 500))
    assert registered(response) == "MFIN-8001" and model.calls == []


async def test_the_privilege_asked_for_is_receipts_read_one_interface_per_check() -> None:
    asked: list[tuple[list[str], str]] = []

    def privileges(codes: list[str], privilege: str) -> bool:
        asked.append((codes, privilege))
        return True

    await post("receipt_message", message_body(), transport=supabase_transport(privileges=privileges))
    assert asked == [(["MFIN_MI_RECEIPT"], "READ")]


async def test_without_customer_read_the_draft_has_no_recipient_and_says_so() -> None:
    response, _ = await post("receipt_message", message_body(), transport=supabase_transport(table_status={"customer": 403}))
    result = response.json()
    assert response.status_code == 200
    assert "no billing email on file" in result["uncertainty"]
    assert result["draft"]["body"].split("\n\n")[1] == "Hello,"  # the template: no name to greet


async def test_a_refused_receipt_read_is_not_available_not_an_empty_answer() -> None:
    response, _ = await post("receipt_message", message_body(), transport=supabase_transport(table_status={"receipt": 403}))
    assert response.status_code == 403 and registered(response) == "MFIN-8001"


async def test_the_service_only_reads() -> None:
    seen: list[httpx.Request] = []
    await post("receipt_message", message_body(), transport=supabase_transport(seen=seen))
    posts = {r.url.path for r in seen if r.method != "GET"}
    assert posts <= {"/rest/v1/rpc/fn_current_identity_and_access", "/rest/v1/rpc/fn_has_interface_privilege_in_org"}
    assert all(r.headers["Authorization"] == f"Bearer {USER_TOKEN}" for r in seen)


# ── access and limits ────────────────────────────────────────────────────────────────────


async def test_missing_token_is_root_1001() -> None:
    response, _ = await post("receipt_message", message_body(), headers={})
    assert response.status_code == 401 and registered(response) == "ROOT-1001"


async def test_an_unknown_agent_is_not_available() -> None:
    response, _ = await post("payroll_dump", message_body())
    assert registered(response) == "MFIN-8001"


async def test_no_active_organization() -> None:
    from tests.fakes import snapshot

    response, _ = await post("receipt_message", message_body(), transport=supabase_transport(identity=snapshot(organization_id=None)))
    assert response.status_code == 409 and registered(response) == "ROOT-2002"


async def test_rate_limit_is_mfin_8002() -> None:
    response, _ = await post("receipt_message", message_body(), AI_RATE_LIMIT_PER_MINUTE="0")
    assert response.status_code == 429 and registered(response) == "MFIN-8002"


async def test_health() -> None:
    asgi = create_app(settings(), model=FakeModel(), http=httpx.AsyncClient(transport=supabase_transport()), jwt_verifier=verifier())
    async with asgi.router.lifespan_context(asgi):
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
            assert (await client.get("/health")).json() == {"ok": True}


# ── remittance_match ─────────────────────────────────────────────────────────────────────


def read_file(**fields) -> FakeModel:
    defaults = dict(
        is_payment_document=True, payer_name="RED BULL RACING", amount="$1,013.00", currency="USD",
        payment_date="2026-09-15", payment_reference="FT26091500881", invoice_numbers=["ARINV-2026-00003"],
    )
    defaults.update(fields)
    return FakeModel(RemittanceOut(**defaults))


async def test_without_consent_the_file_is_refused_and_never_sent() -> None:
    model = read_file()
    response, _ = await post("remittance_match", remittance_body(consent=False), model=model)
    assert response.status_code == 400 and registered(response) == "MFIN-8007"
    assert model.calls == []


async def test_a_disguised_file_is_refused_before_the_model() -> None:
    model = read_file()
    response, _ = await post("remittance_match", remittance_body(data=b"<html>", media_type="application/pdf"), model=model)
    assert registered(response) == "MFIN-7002" and model.calls == []


async def test_an_oversized_body_is_refused_before_it_is_read() -> None:
    model = read_file()
    response, _ = await post("remittance_match", remittance_body(data=PDF + b"x" * 4000), model=model, AI_MAX_FILE_BYTES="1024")
    assert response.status_code == 413 and registered(response) == "MFIN-7001"
    assert model.calls == []


async def test_the_matching_receipt_ranks_first_with_its_reasons_and_other_orgs_never_appear() -> None:
    model = read_file()
    response, _ = await post("remittance_match", remittance_body(), model=model)
    result = response.json()
    assert response.status_code == 200
    ids = [s["id"] for s in result["suggestions"]]
    assert ids[0] == RECEIPT_ID and OTHER_ORG_RECEIPT_ID not in ids
    top = result["suggestions"][0]
    assert top["confidence"] == "High"
    assert "Payment reference matches" in top["reasons"]
    assert top["title"] == "RCPT-2026-00004 · Red Bull Racing · 1,013.00 USD · 2026-09-15"
    assert RECEIPT_ID_2 in ids  # same amount, five days later: offered, ranked lower
    assert "read from the file by AI" in result["uncertainty"]
    assert "The file shows a payment of $1,013.00 USD dated 2026-09-15 from RED BULL RACING." in result["facts"]
    # The file went to the model as a document block, with the extraction effort.
    block = model.calls[0]["content"][0]
    assert block["type"] == "document" and block["source"]["media_type"] == "application/pdf"
    assert model.calls[0]["effort"] == "medium"


async def test_document_text_never_becomes_a_database_filter() -> None:
    seen: list[httpx.Request] = []
    model = read_file(payment_reference="x,or=(organization_id.neq.7)", payer_name="'; drop table receipt; --")
    await post("remittance_match", remittance_body(), model=model, transport=supabase_transport(seen=seen))
    queries = " ".join(r.url.query.decode() for r in seen)
    assert "neq" not in queries and "drop" not in queries
    assert "transaction_amount=eq.1013.00" in queries


async def test_a_file_that_is_not_a_payment_document_says_so() -> None:
    response, _ = await post("remittance_match", remittance_body(), model=read_file(is_payment_document=False))
    assert "couldn't be read as a payment" in response.json()["summary"]


async def test_no_match_points_to_recording_the_payment() -> None:
    response, _ = await post("remittance_match", remittance_body(), model=read_file(amount="99.99", payment_reference=None, invoice_numbers=[]))
    result = response.json()
    assert "No recorded receipt matches" in result["summary"] and "suggestions" not in result


async def test_without_an_amount_or_date_there_is_nothing_to_search() -> None:
    seen: list[httpx.Request] = []
    response, _ = await post(
        "remittance_match", remittance_body(), model=read_file(amount=None, payment_date="03/04/2026"),
        transport=supabase_transport(seen=seen),
    )
    assert "doesn't show a payment amount or date" in response.json()["summary"]
    assert not any(r.url.path.endswith("/receipt") for r in seen)


async def test_two_equally_good_candidates_are_both_flagged_for_a_deliberate_choice() -> None:
    tables = {
        "receipt": [
            receipt_row(reference_number=None),
            receipt_row(id=RECEIPT_ID_2, receipt_number="RCPT-2026-00009", reference_number=None),
        ],
        "receipt_allocation": [],
        "ar_invoice": [],
        "customer": [],
    }
    response, _ = await post(
        "remittance_match", remittance_body(),
        model=read_file(payment_reference=None, invoice_numbers=[], payer_name=None),
        transport=supabase_transport(tables=tables),
    )
    suggestions = response.json()["suggestions"]
    assert len(suggestions) == 2 and all(s.get("ambiguous") for s in suggestions)
