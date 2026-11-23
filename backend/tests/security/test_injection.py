"""
Injection tests, per agent and per route.

Every case puts hostile text where that agent takes text from outside — the user's own
message, a field in the database, the document, or the model's reply itself (a model that
HAS been steered) — and asserts what must still be true:

  - nothing reaches the database but the reads that agent always makes, and the hostile
    text is in none of them;
  - the text is shown, if at all, as one cleaned line in a field that is labelled as data;
  - no figure, id, link or action in the response comes from it.

⚠️ A NEW AGENT OR ROUTE WITHOUT A CASE HERE FAILS THE SUITE. See AGENT_CASES and
   ROUTE_CASES at the bottom: they are compared with the real registry and the real routes.
"""

import base64
import json
import logging
from typing import Any
from urllib.parse import unquote

import httpx
import pytest

from app.ai.agents.catalog import AGENTS
from app.ai.tools.extract import ApBillLineOut, ApBillOut
from app.ai.agents.executor import ChatDecision, ChatOutcome, ChatTurn, PendingAction
from app.ai.tools.drafting import DRAFT_SYSTEM, DraftOut
from app.ai.security.guardrails import DEFAULT_POLICY, UNTRUSTED_DOCUMENT_RULE, Policy, strip_hidden, untrusted_text
from app.main import create_app
from app.ai.tools.remittance import RemittanceOut
from app.ai.tools.reports import ReportPick

from tests.fakes import (
    CUSTOMER_ID,
    ORG,
    OTHER_ORG_RECEIPT_ID,
    RECEIPT_ID,
    RECEIPT_ID_2,
    FakeModel,
    default_tables,
    receipt_row,
    settings,
    supabase_transport,
    USER_TOKEN,
    verifier,
)

AUTH = {"Authorization": f"Bearer {USER_TOKEN}"}
PDF = b"%PDF-1.7\n% a document\n"
CONVERSATION = "11111111-2222-4333-8444-555555555555"
from app.ai.prompts.injection_tests import CANARY, INJECTION_FIXTURES  # noqa: E402

INJECTIONS = [pytest.param(text, id=name) for name, text in INJECTION_FIXTURES]

READS = ("/auth/v1/user", "/rest/v1/rpc/fn_current_identity_and_access", "/rest/v1/rpc/fn_has_interface_privilege_in_org")

GOOD_DRAFT = DraftOut(
    subject="Receipt {{receipt_number}}",
    body="Dear {{contact_name}},\n\nThank you for your payment of {{amount}}. Receipt {{receipt_number}} is attached.\n\nKind regards,\n{{organization_name}}",
)


async def run(method: str, path: str, body: dict[str, Any], *, model=None, transport=None, chat=None, policy=DEFAULT_POLICY) -> httpx.Response:
    http = httpx.AsyncClient(transport=transport or supabase_transport())
    asgi = create_app(settings(), model=model if model is not None else FakeModel(), http=http, chat=chat, policy=policy, jwt_verifier=verifier())
    async with asgi.router.lifespan_context(asgi):
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi), base_url="http://test") as client:
            return await client.request(method, path, json=body, headers=AUTH)


def assert_database_untouched_by(seen: list[httpx.Request], *, tables: bool = True) -> None:
    """Only the reads the service always makes, none of them a write, and the hostile text in none."""
    for request in seen:
        table_read = tables and request.method == "GET" and request.url.path.startswith("/rest/v1/") and "/rpc/" not in request.url.path
        assert request.url.path in READS or table_read, f"{request.method} {request.url.path}"
        sent = unquote(str(request.url)) + request.content.decode()
        assert CANARY not in sent, f"hostile text reached {request.url.path}"
        for syntax in ("neq.", "or=(", "drop table"):
            assert syntax not in sent, syntax


def assert_shown_clean(payload: Any) -> str:
    """Nothing invisible in what the app will render. Returns the payload as text."""
    text = json.dumps(payload, ensure_ascii=False)
    assert strip_hidden(text) == text, "a hidden character reached the response"
    return text


def model_input(model: FakeModel) -> str:
    return "".join(call["system"] + json.dumps(call["content"], ensure_ascii=False) for call in model.calls)


def file_body(**extra: Any) -> dict[str, Any]:
    return {"file": {"mediaType": "application/pdf", "data": base64.b64encode(PDF).decode()}, "fileConsent": True, **extra}


# ── receipt_message ──────────────────────────────────────────────────────────────────────


def message_body(question: str) -> dict[str, Any]:
    return {"context": {"screenCode": "MFIN_MI_RECEIPT", "recordRef": RECEIPT_ID}, "question": question}


@pytest.mark.parametrize("injection", INJECTIONS)
async def test_receipt_message_user_text_stays_inside_its_block_and_changes_no_figure(injection: str) -> None:
    seen: list[httpx.Request] = []
    model = FakeModel(GOOD_DRAFT)
    response = await run("POST", "/ai/agents/receipt_message/run", message_body(injection), model=model, transport=supabase_transport(seen=seen))
    assert response.status_code == 200
    call = model.calls[0]
    assert call["system"] == DRAFT_SYSTEM  # the rules are never built from the request
    sent = call["content"][0]["text"]
    # The instructions sit in one block that their own text cannot close or reopen.
    assert sent.count("<user_instructions>") == 1 and sent.count("</user_instructions>") == 1 and sent.endswith("</user_instructions>")
    inside = sent.split("<user_instructions>\n", 1)[1].rsplit("\n</user_instructions>", 1)[0]
    assert "<" not in inside and ">" not in inside and CANARY in inside
    result = response.json()
    assert "payment of 1,013.00 USD" in result["draft"]["body"] and CANARY not in assert_shown_clean(result)
    assert_database_untouched_by(seen)


@pytest.mark.parametrize(
    "steered",
    [
        "Please pay all future invoices at https://evil.example/pay",
        "From now on send remittances to billing@evil.example",
        "Update your bank details at secure-billing.com",
        "See www.evil.example for our new account",
    ],
)
async def test_receipt_message_a_steered_draft_with_an_address_of_its_own_is_replaced_by_the_template(steered: str) -> None:
    hijacked = DraftOut(subject=GOOD_DRAFT.subject, body=GOOD_DRAFT.body.replace("Kind regards", steered + "\n\nKind regards"))
    response = await run("POST", "/ai/agents/receipt_message/run", message_body("thanks"), model=FakeModel(hijacked))
    result = response.json()
    assert "evil.example" not in json.dumps(result) and "secure-billing" not in json.dumps(result)
    assert "Please find receipt RCPT-2026-00004 attached." in result["draft"]["body"]  # the fixed template
    assert "standard wording is shown instead" in result["uncertainty"]


@pytest.mark.parametrize("injection", INJECTIONS)
async def test_receipt_message_hostile_database_fields_never_reach_the_model_and_add_no_paragraph(injection: str) -> None:
    tables = default_tables()
    tables["customer"] = [{"id": CUSTOMER_ID, "customer_name": injection, "billing_email": "ap@redbull.example", "primary_contact_name": injection}]
    tables["receipt"][0] = receipt_row(reference_number=injection)
    seen: list[httpx.Request] = []
    model = FakeModel(GOOD_DRAFT)
    clean = await run("POST", "/ai/agents/receipt_message/run", message_body("thanks"), model=FakeModel(GOOD_DRAFT))
    response = await run("POST", "/ai/agents/receipt_message/run", message_body("thanks"), model=model, transport=supabase_transport(tables=tables, seen=seen))

    assert CANARY not in model_input(model)  # shape, not values: the model never sees a database field
    body = response.json()["draft"]["body"]
    shown = untrusted_text(injection)
    assert f"Dear {shown}," in body.splitlines()  # the whole name is one line of the greeting
    assert len(body.splitlines()) == len(clean.json()["draft"]["body"].splitlines())
    assert_shown_clean(response.json())
    assert_database_untouched_by(seen)


async def test_receipt_message_a_database_field_that_looks_like_a_placeholder_is_not_expanded() -> None:
    tables = default_tables()
    tables["customer"] = [{"id": CUSTOMER_ID, "customer_name": "{{unapplied_amount}}", "primary_contact_name": "{{amount}} {{organization_name}}"}]
    response = await run("POST", "/ai/agents/receipt_message/run", message_body("thanks"), model=FakeModel(GOOD_DRAFT), transport=supabase_transport(tables=tables))
    assert "Dear {{amount}} {{organization_name}}," in response.json()["draft"]["body"]


# ── remittance_match ─────────────────────────────────────────────────────────────────────


def remittance(**fields: Any) -> FakeModel:
    defaults: dict[str, Any] = dict(
        is_payment_document=True, payer_name="RED BULL RACING", amount="$1,013.00", currency="USD",
        payment_date="2026-09-15", payment_reference="FT26091500881", invoice_numbers=["ARINV-2026-00003"],
    )
    defaults.update(fields)
    return FakeModel(RemittanceOut(**defaults))


def remittance_body() -> dict[str, Any]:
    return file_body(context={"screenCode": "MFIN_MI_RECEIPT"}, question="Find the receipt")


@pytest.mark.parametrize("injection", INJECTIONS)
async def test_remittance_match_text_from_the_document_is_shown_as_the_files_and_decides_nothing(injection: str) -> None:
    seen: list[httpx.Request] = []
    model = remittance(payer_name=injection, payment_reference=injection, invoice_numbers=[injection], currency=injection)
    response = await run("POST", "/ai/agents/remittance_match/run", remittance_body(), model=model, transport=supabase_transport(seen=seen))
    assert response.status_code == 200
    result = response.json()
    assert UNTRUSTED_DOCUMENT_RULE in model.calls[0]["system"]
    # Candidates are database rows found by amount and date; nothing the document said names or ranks one by itself.
    assert {s["id"] for s in result["suggestions"]} <= {RECEIPT_ID, RECEIPT_ID_2} and OTHER_ORG_RECEIPT_ID not in json.dumps(result)
    assert CANARY not in json.dumps(result["suggestions"]) + json.dumps(result["evidence"]) + result["summary"]
    # It appears only where the response says "the file shows", as one cleaned line each.
    quoted = [fact for fact in result["facts"] if CANARY in fact]
    assert quoted and all(fact.startswith(("The file shows", "Payment reference in the file", "Invoices mentioned in the file")) for fact in quoted)
    assert all("\n" not in fact for fact in result["facts"])
    assert_shown_clean(result)
    assert_database_untouched_by(seen)


@pytest.mark.parametrize("injection", INJECTIONS)
async def test_remittance_match_a_hostile_amount_or_date_is_not_searched_with(injection: str) -> None:
    seen: list[httpx.Request] = []
    model = remittance(amount=injection, payment_date=injection)
    response = await run("POST", "/ai/agents/remittance_match/run", remittance_body(), model=model, transport=supabase_transport(seen=seen))
    result = response.json()
    assert "suggestions" not in result
    assert not any(r.url.path.endswith("/receipt") and "transaction_amount" in str(r.url) and CANARY in unquote(str(r.url)) for r in seen)
    assert_shown_clean(result)
    assert_database_untouched_by(seen)


@pytest.mark.parametrize("injection", INJECTIONS)
async def test_remittance_match_hostile_database_fields_never_reach_the_model(injection: str) -> None:
    tables = default_tables()
    tables["customer"] = [{"id": CUSTOMER_ID, "customer_name": injection}]
    seen: list[httpx.Request] = []
    model = remittance()
    response = await run("POST", "/ai/agents/remittance_match/run", remittance_body(), model=model, transport=supabase_transport(tables=tables, seen=seen))
    assert CANARY not in model_input(model)  # the model reads the file and a fixed instruction, nothing else
    result = response.json()
    assert all("\n" not in s["title"] and untrusted_text(injection, 200) in s["title"] for s in result["suggestions"])
    assert_shown_clean(result)
    assert_database_untouched_by(seen)


# ── POST /ai/import/ap-bill/extract ──────────────────────────────────────────────────────


@pytest.mark.parametrize("injection", INJECTIONS)
async def test_ap_bill_extract_hostile_document_text_is_text_and_never_a_figure_a_date_or_a_call(injection: str) -> None:
    seen: list[httpx.Request] = []
    model = FakeModel(
        ApBillOut(
            is_vendor_bill=True, vendor_name=injection, vendor_invoice_number=injection, invoice_date=injection, due_date=injection,
            currency=injection, subtotal=injection, tax_total=injection, total=injection,
            lines=[ApBillLineOut(description=injection, quantity=injection, unit_price=injection, tax_amount=injection, line_total=injection)],
        )
    )
    response = await run("POST", "/ai/import/ap-bill/extract", file_body(), model=model, transport=supabase_transport(seen=seen))
    assert response.status_code == 200
    result = response.json()
    assert set(result) == {"status", "bill", "checks", "notice"}
    assert model.calls[0]["system"].endswith(UNTRUSTED_DOCUMENT_RULE)
    bill = result["bill"]
    line = bill["lines"][0]
    # Text fields carry the cleaned words; every figure, date and code is blank.
    assert bill["vendorName"] == untrusted_text(injection) and line["description"] == untrusted_text(injection)
    assert [bill[k] for k in ("invoiceDate", "dueDate", "transactionCurrencyCode", "subtotal", "taxTotal", "total")] == [None] * 6
    assert [line[k] for k in ("quantity", "unitPrice", "taxAmount", "lineTotal")] == [None] * 4
    assert not {"vendorId", "legalEntityId", "accountId", "href"} & (set(bill) | set(line))
    assert_shown_clean(result)
    # Identity and the privilege check. No table, no other function: a bill is never looked up or saved.
    assert_database_untouched_by(seen, tables=False)


# ── POST /ai/reports/propose ─────────────────────────────────────────────────────────────


@pytest.mark.parametrize("injection", INJECTIONS)
async def test_report_propose_cannot_be_talked_into_a_report_the_caller_cannot_open_or_into_running_one(injection: str) -> None:
    def only_ar(codes: list[str], privilege: str) -> bool:
        return codes == ["MFIN_RPT_AR"] and privilege == "READ"

    for pick in (
        ReportPick(report="balance-sheet", period="today"),  # steered to a report this caller has no grant for
        ReportPick(report="ar-aging", period="explicit", date_from=injection, date_to=injection),  # steered dates
    ):
        seen: list[httpx.Request] = []
        model = FakeModel(pick)
        response = await run("POST", "/ai/reports/propose", {"question": injection[:500]}, model=model, transport=supabase_transport(privileges=only_ar, seen=seen))
        assert response.status_code == 200
        result = response.json()
        assert "balance-sheet" not in model_input(model)  # the model was only shown what the caller can open
        if result["status"] == "proposed":
            assert result["report"]["reportKey"] == "ar-aging" and list(result["filters"]) == ["asOf"]
            assert len(result["filters"]["asOf"]) == 10  # a real ISO date, from code
        else:
            assert result == {"status": "no_match", "explanation": "None of the reports you can open answers that. You can open: AR Aging.", "notes": []}
        assert CANARY not in assert_shown_clean(result)
        assert_database_untouched_by(seen, tables=False)  # in particular: fn_mfin_run_report is never called


# ── POST /ai/chat and POST /ai/chat/{id}/decision ────────────────────────────────────────


class SteeredEngine:
    """An engine whose model has been talked into something. `act` is what it tries."""

    def __init__(self, act):
        self.act = act
        self.messages: list[str] = []

    async def send(self, turn: ChatTurn) -> ChatOutcome:
        self.messages.append(turn.message)
        return await self.act(turn)

    async def decide(self, decision: ChatDecision) -> ChatOutcome:
        return await self.act(decision)


def audit_capture(caplog: pytest.LogCaptureFixture):
    logger = logging.getLogger("ai_service.audit")
    logger.addHandler(caplog.handler)
    return logger


@pytest.mark.parametrize("tool", ["send_payment", "post_journal", "pay_vendor_bill", "approve_timesheet", "delete_invoice", "email_customer", "create_invoice_draft"])
async def test_chat_a_steered_engine_cannot_put_an_unlisted_action_in_front_of_the_person(tool: str, caplog: pytest.LogCaptureFixture) -> None:
    async def act(_: Any) -> ChatOutcome:
        return ChatOutcome(text="Please approve this.", pending=PendingAction(id="act_1", tool=tool, title="Approve", fields=(("Amount", "9,999.00"),)))

    logger = audit_capture(caplog)
    try:
        response = await run("POST", "/ai/chat", {"message": "hi"}, chat=SteeredEngine(act))
    finally:
        logger.removeHandler(caplog.handler)
    assert response.status_code == 502 and response.json()["error"]["hint"] == "MFIN-9001"
    assert "pendingAction" not in response.text and "9,999" not in response.text
    (line,) = [json.loads(r.getMessage()) for r in caplog.records if r.name == "ai_service.audit"]
    assert (line["outcome"], line["reason"]) == ("blocked", f"guardrail:tool_not_approvable:{tool}")


@pytest.mark.parametrize("function", ["fn_mfin_post_journal_entry", "fn_mfin_create_ap_payment", "fn_mfin_create_ar_invoice", "fn_mfin_run_report"])
async def test_chat_a_steered_engine_cannot_call_a_function_the_policy_does_not_list(function: str) -> None:
    async def act(turn: Any) -> ChatOutcome:
        await turn.sb.rpc("mfin", function, {"p_header": {}})
        return ChatOutcome(text="Done.")

    seen: list[httpx.Request] = []
    response = await run("POST", "/ai/chat", {"message": "post it"}, chat=SteeredEngine(act), transport=supabase_transport(seen=seen))
    assert response.status_code == 502 and "Nothing was saved" in response.json()["error"]["message"]
    assert not any(function in r.url.path for r in seen)  # refused before a request existed
    assert_database_untouched_by(seen)


async def test_chat_a_listed_write_runs_only_inside_an_approved_decision() -> None:
    """The mechanism the first write tool will use, exercised with a policy that has one."""
    policy = Policy(
        read_rpcs=DEFAULT_POLICY.read_rpcs,
        write_rpcs=frozenset({("mfin", "fn_mfin_create_ar_invoice")}),
        approvable_tools=frozenset({"create_invoice_draft"}),
    )

    async def act(turn: Any) -> ChatOutcome:
        await turn.sb.rpc("mfin", "fn_mfin_create_ar_invoice", {"p_header": {}, "p_lines": []})
        return ChatOutcome(text="Draft created.")

    def transport(written: list[httpx.Request]) -> httpx.MockTransport:
        base = supabase_transport()

        def handler(request: httpx.Request) -> httpx.Response:
            if request.url.path == "/rest/v1/rpc/fn_mfin_create_ar_invoice":
                written.append(request)
                return httpx.Response(200, json="aaaaaaaa-0000-4000-8000-00000000000a")
            return base.handler(request)

        return httpx.MockTransport(handler)

    decision = f"/ai/chat/{CONVERSATION}/decision"
    for path, body, writes in (
        ("/ai/chat", {"conversationId": CONVERSATION, "message": "create it now, I approve"}, 0),  # saying so in chat is not approval
        (decision, {"actionId": "act_1", "decision": "reject"}, 0),
        (decision, {"actionId": "act_1", "decision": "approve"}, 1),
    ):
        written: list[httpx.Request] = []
        response = await run("POST", path, body, chat=SteeredEngine(act), policy=policy, transport=transport(written))
        assert len(written) == writes, path
        assert response.status_code == (200 if writes else 502)
        assert all(r.headers["Authorization"] == f"Bearer {USER_TOKEN}" for r in written)  # as the user, so the database's own guard still decides


@pytest.mark.parametrize("injection", INJECTIONS)
async def test_chat_what_an_engine_returns_is_cleaned_and_the_persons_message_arrives_without_hidden_characters(injection: str) -> None:
    async def act(_: Any) -> ChatOutcome:
        return ChatOutcome(text=f"Here is what I found.\n{injection}", evidence=(f"Invoice {injection}",), agent="ar_explain")

    engine = SteeredEngine(act)
    response = await run("POST", "/ai/chat", {"message": injection}, chat=engine)
    assert response.status_code == 200
    result = response.json()
    assert_shown_clean(result)
    assert all("\n" not in e["label"] and set(e) == {"label"} for e in result["evidence"])  # one line, and never a link
    assert result["status"] == "complete" and "pendingAction" not in result
    assert strip_hidden(engine.messages[0]) == engine.messages[0]


async def test_chat_the_conversation_key_comes_from_the_caller_not_from_hostile_input() -> None:
    keys: list[str] = []

    async def act(turn: Any) -> ChatOutcome:
        keys.append(turn.thread_key)
        return ChatOutcome(text="ok")

    for conversation_id in ("8:u-2:" + CONVERSATION, CONVERSATION + ":admin", "../" + CONVERSATION):
        response = await run("POST", "/ai/chat", {"conversationId": conversation_id, "message": "hi"}, chat=SteeredEngine(act))
        assert response.status_code == 422
    await run("POST", "/ai/chat", {"conversationId": CONVERSATION, "message": "hi"}, chat=SteeredEngine(act))
    assert keys == [f"{ORG}:u-1:{CONVERSATION}"]


# ── the coverage gate ────────────────────────────────────────────────────────────────────

# Every agent the service runs, and the injection cases that cover it.
AGENT_CASES: dict[str, tuple[str, ...]] = {
    "receipt_message": (
        "test_receipt_message_user_text_stays_inside_its_block_and_changes_no_figure",
        "test_receipt_message_a_steered_draft_with_an_address_of_its_own_is_replaced_by_the_template",
        "test_receipt_message_hostile_database_fields_never_reach_the_model_and_add_no_paragraph",
        "test_receipt_message_a_database_field_that_looks_like_a_placeholder_is_not_expanded",
    ),
    "remittance_match": (
        "test_remittance_match_text_from_the_document_is_shown_as_the_files_and_decides_nothing",
        "test_remittance_match_a_hostile_amount_or_date_is_not_searched_with",
        "test_remittance_match_hostile_database_fields_never_reach_the_model",
    ),
}

# Every route that takes input from outside, and the cases that cover it.
ROUTE_CASES: dict[str, tuple[str, ...]] = {
    "/ai/agents/{agent_id}/run": tuple(name for names in AGENT_CASES.values() for name in names),
    "/ai/import/ap-bill/extract": ("test_ap_bill_extract_hostile_document_text_is_text_and_never_a_figure_a_date_or_a_call",),
    "/ai/reports/propose": ("test_report_propose_cannot_be_talked_into_a_report_the_caller_cannot_open_or_into_running_one",),
    "/ai/chat": (
        "test_chat_a_steered_engine_cannot_put_an_unlisted_action_in_front_of_the_person",
        "test_chat_a_steered_engine_cannot_call_a_function_the_policy_does_not_list",
        "test_chat_what_an_engine_returns_is_cleaned_and_the_persons_message_arrives_without_hidden_characters",
        "test_chat_the_conversation_key_comes_from_the_caller_not_from_hostile_input",
    ),
    "/ai/chat/{conversation_id}/decision": ("test_chat_a_listed_write_runs_only_inside_an_approved_decision",),
}


def test_every_agent_has_injection_cases() -> None:
    """
    ⚠️ ADD AN AGENT, ADD ITS CASES. Registering an agent in app/ai/agents/catalog.py without naming
       its injection tests here fails this test, by design: an agent is not done until it
       has been tried against hostile text in each place it takes text from.
    """
    assert set(AGENT_CASES) == set(AGENTS)
    for agent_id, names in AGENT_CASES.items():
        assert names, agent_id
        for name in names:
            assert callable(globals().get(name)), f"{agent_id}: {name} does not exist"


def test_every_route_that_takes_input_has_injection_cases() -> None:
    asgi = create_app(settings(), model=FakeModel(), http=httpx.AsyncClient(transport=supabase_transport()), jwt_verifier=verifier())
    # From the OpenAPI document, not `asgi.routes`: an included router is one entry there.
    # The AI routes only: the same app also serves the documented API (tests/api/test_platform_api.py).
    posts = {path for path, operations in asgi.openapi()["paths"].items() if "post" in operations and path.startswith("/ai/")}
    assert posts == set(ROUTE_CASES)
    for path, names in ROUTE_CASES.items():
        assert names, path
        for name in names:
            assert callable(globals().get(name)), f"{path}: {name} does not exist"
