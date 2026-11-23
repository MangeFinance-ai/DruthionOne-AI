# Druthion One AI routes (`backend/app/ai/`)

> This is the AI part of the Druthion One backend. The backend as a whole — how to run it, the
> documented API beside these routes, and the file map — is in [`backend/README.md`](../../README.md).
> Source paths below are relative to `backend/app/`; test paths to `backend/`.

The backend for the app's contextual AI buttons: the live side of the executor seam in
`src/features/mfin/ai/` (`createLiveExecutor` in `services/aiServiceExecutor.ts`). Each button
runs one agent, the service returns an `AgentResult` (`types/aiAgent.types.ts`), and the AI
drawer renders it.

Today it runs two agents, both on **Money In → Receipts**:

| Agent | Button | What it does |
|---|---|---|
| `receipt_message` | Draft receipt email | Drafts the covering email for the open receipt. Code reads the posted receipt; Claude writes the wording with placeholders; code fills in every figure. |
| `remittance_match` | Match a remittance | The user uploads a customer's remittance advice and consents for that file. Claude transcribes the payment details, and code finds and ranks the recorded receipts it may refer to. |

Neither one writes anything, and nothing is sent. The person copies the draft, attaches the
printed receipt (Print, then Save as PDF) and sends it from their own email. The platform has
sender configuration but no mail provider.

```
Browser (Receipts screen)              backend (app/ai)                            Supabase (as the user)
AIAssistButton → useAgentExecution     POST /ai/agents/{id}/run
  createLiveExecutor ──Bearer JWT──►    1 fn_current_identity_and_access ──────────► who, active organization
                                        2 fn_has_interface_privilege_in_org ───────► MFIN_MI_RECEIPT READ?
                                        3 read receipt / allocations / customer ───► RLS
                                        4 Claude: wording or transcription only
  AIAssistantDrawer ◄── AgentResult ──  5 code fills figures / ranks matches; one audit log line
```

## The API

Every route takes `Authorization: Bearer <the user's Supabase access token>` and nothing else as
a credential. `core/dependencies.py` (the Gateway) is the one place that verifies it: Supabase Auth says whether the
token is good, and `admin.fn_current_identity_and_access` (called with that token) says who the
user is and which organization is active. No JWT claim is trusted for either.

| Route | What it does | Needs | State |
|---|---|---|---|
| `GET /ai/agents` | Lists the agents this user may run, and whether chat is on. A courtesy list for the app; every run route asks the database again. | A usable account | Works |
| `POST /ai/agents/{id}/run` | Runs one contextual agent (the two above). | The agent's interface privilege | Works |
| `POST /ai/chat` | One chat turn. Issues the conversation id on the first turn. | At least one usable agent | Route works, **no engine yet**: answers 503 |
| `POST /ai/chat/{id}/decision` | Approves or rejects the write a chat turn prepared. The only way a write can happen. | Same as chat | Route works, **no engine yet**: answers 503 |
| `POST /ai/import/ap-bill/extract` | Reads an uploaded supplier bill into the New bill form's fields, with consent for that file. Writes nothing and looks nothing up. | CREATE on `MFIN_MO_INVOICE` | Works |
| `POST /ai/reports/propose` | Picks one of the six standard reports and its dates from a plain-language request. The app runs the report. | READ on at least one `MFIN_RPT_*` | Works |

Request bodies are in `app/api/schemas/ai.py`. All but the agent list count against the per-user limit.

**Chat is a seam, not an implementation.** `ai/agents/executor.py` defines `ChatEngine` (`send`, `decide`) and
what the routes hand it: the verified caller, a database client that is the user, the agents the
user may use, and a thread key. The key is `organization:user:conversation`, built from the
verified caller, so a conversation id copied from someone else reaches a different, empty thread.
`create_app(chat=...)` takes the engine. The coordinator, tool gate, tools and session store are
the engine's job and are not built.

**AP bill extraction** (`ai/tools/extract.py`) returns `status`, `bill`, `checks` and `notice`. The model
transcribes; code parses every figure and date and checks the bill's arithmetic against itself
(line amounts, subtotal, total, date order). A check flags a disagreement and never corrects a
value. Credits and negative amounts are left blank for the person to enter. The ids a vendor
invoice needs (vendor, legal entity, book, period, payment term, account) are never proposed.

**Report proposals** (`ai/tools/reports.py`) return `status`, `report`, `filters`, `explanation` and
`notes`. The model sees the request and the titles of the reports the user can open, and returns
a report key and a period name. Code turns "last quarter" into dates. Periods are calendar
periods resolved against the service's UTC date, not the organization's fiscal calendar, and the
response shows the actual dates. `tests/ai/test_reports.py` fails if the report keys or interface
codes drift from `mfin-ledger.gateway.ts`.

## Guardrails

`ai/security/guardrails.py` holds them, so there is one place to read what the model can never cause,
whatever a document, a database field, a user's message or the model itself says.

**Document text is untrusted data.**
- A file reaches the model only if the system prompt contains `UNTRUSTED_DOCUMENT_RULE`.
  `GuardedModel` wraps the model and refuses the call otherwise, so an agent that forgets the
  sentence fails on its first run, before the file is sent.
- Text from a file or a database field is shown through `untrusted_text`: one line, hidden
  characters removed (direction overrides, zero-width and "tag" characters), length capped. This
  covers customer names and references read from the database, not only documents.
- A user's instructions placed inside a prompt block go through `as_data`, so they cannot close
  the block. Request text loses hidden characters before validation (`app/api/schemas/ai.py`).
- A receipt email the model drafts is rejected if it contains a link, a domain or an email
  address of its own (`has_link`), as it already was for a digit. The fixed template is used.

**No send, post or pay tools.**
- The database client calls only the functions a `Policy` lists. The default lists the identity
  read and the privilege check, **no write, and no approvable tool**. An unlisted function is
  refused before a request is built.
- A function listed as a write runs only inside an approved decision: `approved_write` is set in
  one place, the decision route, and only for `"approve"`.
- A tool, write function or agent whose name contains a forbidden verb (send, email, post, pay,
  transfer, refund, approve, confirm, void, reverse, delete, submit, issue and a few more) cannot
  be registered at all; the policy or the app refuses to build.
- A pending action from a chat engine is shown only if its tool is in `approvable_tools`.
- The client has no insert, update or delete method, and settings hold no service-role key and
  no mail or payment configuration.

**Injection tests per agent.** `tests/security/test_injection.py` runs nine hostile strings through every
agent and route, in each place it takes text from: the user's message, database fields, the
document, and the model's own reply (a model that has been steered). `AGENT_CASES` and
`ROUTE_CASES` there are compared with the real registry and routes, so **an agent or route added
without injection cases fails the suite**.

A tripped guardrail answers `MFIN-9001` (nothing was saved, because the call was never made) and
writes `outcome: blocked, reason: guardrail:<what>` on the audit line.

Adding the first write tool means changing `DEFAULT_POLICY`, and `tests/security/test_guardrails.py` pins
its contents so that change is visible in review.

## The rules it is built on

These are the AI program's non-negotiable rules, and where each one is enforced:

1. **The user's token, never a service key.** `ai/tools/reads.py` sends the user's access token with
   the anon key, and RLS and the `admin.fn_*` guards apply as they do in the browser. The caller
   comes from `admin.fn_current_identity_and_access`, not from JWT claims. Each agent's
   privilege is checked with `admin.fn_has_interface_privilege_in_org`, one interface per check,
   and any error means no (`ai/security/rbac.py`).
2. **The model never computes money, dates or ids.**
   - **Receipt email:** Claude never sees a figure. It gets only the receipt's *shape* ("applied
     to several invoices, some cash unapplied") and writes `{{amount}}`, `{{receipt_number}}`
     and similar placeholders. A draft with any digit outside a placeholder, or with a
     placeholder that has no value, is replaced by a fixed template, and the drawer says so
     (`ai/tools/drafting.py`).
   - **Remittance match:** Claude transcribes the document into a fixed schema. Code parses the
     amount, searches by amount and date, and scores candidates with a written-down rule
     (`ai/tools/remittance.py`).
3. **Read and propose only.** The service has no write, and a test asserts that every request
   it makes is a GET, apart from the two read-only RPCs.
4. **One definition per concept.** The applied and unapplied amounts follow the Receipts
   screen's own rule: only ACTIVE allocations count, and a VOID receipt has nothing unapplied
   (`ai/tools/money.py`, mirroring `mfin-settlement-contracts.ts`).
5. **Sources come from tool results, and document text is untrusted.** Evidence, facts and
   suggestions are built by code from database rows. Text read from a file is labelled as read
   from the file, shown as plain text, and never used as a database filter.
6. **Tested against another tenant, an unprivileged user and injection text.** See
   `tests/api/test_ai_agent_runs.py`.
7. **Audited, with no content in the log.** Each run writes one `ai_agent_run` JSON line with
   the user, organization, agent, record id, file SHA-256 and size, tokens, outcome and duration.
   It never includes the question, the draft or the file.

**Files are opt-in per file (decision D4).** The browser's consent box resets when the file
changes, and the service refuses a file without consent (`MFIN-8007`) before decoding it. The
file is checked by its bytes (PDF, PNG, JPEG or WebP, up to 10 MB), held in memory for the one
request, and never written anywhere. Use an Anthropic account with zero data retention.

**Errors use the platform registry.** Refusals come back as `[MFIN-8001] …` with
`hint: MFIN-8001`, the same shape `admin.fn_app_raise` produces, so `useAgentExecution` shows
the right state: permission denied, rate limited, no evidence, or a retryable failure. The
codes and their wording are copied from
`supabase/ats-adoption/admin_01_app_error_registry_PROPOSED.sql`. `MFIN-8007` is proposed in
`admin_02_ai_file_consent_error_code_PROPOSED.sql`.

## Claude specifics

- Model `claude-opus-5-5` with structured output (`output_config.format`, a JSON schema built
  with `anthropic.transform_schema`).
- Effort is set per task: `low` for drafting, `medium` for reading documents. The `thinking`
  parameter is not sent, because Opus 5.5 always thinks adaptively.
- The service calls `messages.create`, not `messages.parse`, so it can check the stop reason
  before validating. A refusal leads to the template (receipt email) or "couldn't read this
  file" (remittance match), never an error.
- Settings are prefixed `AI_`, because bare `CLAUDE_*` variables are set by other tools.

## Run locally

```sh
cd backend
python3 -m venv .venv && .venv/bin/pip install -e ".[dev]"
cp .env.example .env        # fill SUPABASE_URL, SUPABASE_ANON_KEY, ANTHROPIC_API_KEY
.venv/bin/uvicorn --factory app.main:create_app --port 8000 --reload   # the whole backend, AI routes included
```

Then set `VITE_AI_API_URL=http://localhost:8000` in the app's `.env` and run `npm run dev`. The
buttons appear on Money In → Receipts for users holding READ on `MFIN_MI_RECEIPT`.

## Tests

```sh
.venv/bin/python -m pytest      # no network, no API key: a fake model and a mocked Supabase
```

`tests/ai/test_registry_parity.py` reads `src/features/mfin/ai/agent-registry.ts`. It fails if an
agent here is missing there, or needs a different interface or privilege there.

## Deploy (not done; needs the owner)

Deploy the backend as a separate Cloud Run service next to `druthion-one` (decision D6): `docker
build backend/`, then set:
- `AI_ENV=production`
- `AI_ALLOWED_ORIGINS=<app origin>`
- `SUPABASE_URL` and `SUPABASE_ANON_KEY`
- `ANTHROPIC_API_KEY`, from Secret Manager

After that, set `VITE_AI_API_URL` in the app build.

## Not built yet

- **A durable audit table** (`app_audit.ai_action_log`, T-06). Today the only record is the
  log line.
- **Sending the email.** That waits for a mail provider and the email channel (V2), where a
  template job sends and the model never does.
- **The chat engine** (S02). `/ai/chat` and `/ai/chat/{id}/decision` exist and answer 503 until
  an engine is passed to `create_app`. The engine is the coordinator, the tool gate, the tools and
  the session store; it gets LangChain/LangGraph and its own module, because the pipelines here
  have no tool loop.
- **The other agents in the frontend registry**, which still run on fixtures.
- **The app's side of the new routes.** No screen calls `/ai/agents`, `/ai/import/ap-bill/extract`
  or `/ai/reports/propose` yet.
- **Vendor matching and duplicate detection for an extracted bill.** The extraction returns the
  vendor's name as text; nothing looks the vendor up.
- **Shared rate limiting.** The 30 requests per minute per user limit is per instance.
