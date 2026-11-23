# Druthion One backend

One FastAPI service with two parts:

| Part | Routes | State |
|---|---|---|
| **The documented API** (`app/api/routes/platform/`) | The 62 endpoints of the [API reference](https://druthion-one-docs.netlify.app/apis/overview): `/auth/v1/…`, `/rest/v1/…`, `/functions/v1/…` | **Working.** Each route validates its request, then calls the database function, table, Edge Function or Supabase Auth endpoint it documents, as the signed-in user. Tested against a mocked Supabase, not yet against a live project. |
| **The AI routes** (`app/ai/`) | `/ai/agents`, `/ai/agents/{id}/run`, `/ai/chat`, `/ai/chat/{id}/decision`, `/ai/import/ap-bill/extract`, `/ai/reports/propose` | **Working**, with guardrails and tests. Chat has no engine yet. See [`app/ai/README.md`](app/ai/README.md). |

The documented API uses the reference's own paths, methods, headers and parameter names, so the
[published Postman collection](https://druthion-one-docs.netlify.app/api/druthion-one.postman_collection.json)
works against this service by changing `baseUrl`.

## Where things are

Laid out as in the "DruthionOne Backend Structure" design: `core/` for settings and shared
plumbing, `api/` for thin HTTP controllers, `ai/` for everything the model touches, `models/` for
the LLM factory. Folders for parts not built yet exist, and their `__init__.py` says what belongs
there and its status.

```
backend/
  app/
    main.py                 the app factory: routers, middleware, error handlers, app.state
    core/                   settings and shared plumbing
      config.py               settings, from the environment
      dependencies.py         per-request checks: the documented API's headers; the AI routes' Gateway
      resources.py            what app.state holds: HTTP client, JWT verifier, model
      ratelimit.py            per-user requests per minute
      errors.py               the documented API's two error shapes
      registry_errors.py      the AI routes' registry-coded errors
      documented.py           the API reference as data (documented_endpoints.json beside it)
      upstream.py             forward(...): how every documented route does its work
    api/                    thin HTTP controllers, no business logic
      middleware.py           body-size limit, the /ai/ validation-error shape
      routes/
        agents.py             GET /ai/agents, POST /ai/agents/{id}/run
        chat.py               POST /ai/chat, POST /ai/chat/{id}/decision
        import_bills.py       POST /ai/import/ap-bill/extract
        reports.py            POST /ai/reports/propose
        platform/             the 62 documented endpoints, one module per group (10)
      schemas/
        ai.py                 the /ai/ request bodies
        platform/             the documented API's models, one module per group
    ai/                     everything the model touches (status per folder in ai/__init__.py)
      agents/                 catalog.py, receipt_message.py, remittance_match.py, executor.py
      tools/                  reads, receipts, money, drafting, remittance, extract, reports
      prompts/                base_rules.py, agent_prompts.py, injection_tests.py
      security/               auth.py (JWT), identity.py, rbac.py, guardrails.py
      memory/                 thread_store.py
      observability/          audit.py
      graphs/ rag/ evals/     not built yet
    models/
      llm.py                  the Claude call
  tests/                    mirrors app/: api/, ai/, security/, models/, fakes.py
  deploy/
    Dockerfile, service.yaml
```

SQL stays in `supabase/` (migrations with matching rollbacks, proposals in `supabase/ats-adoption/`),
not in a `backend/migrations/` folder, because that is the repository's migration rule.

## The documented API: where the business logic is

The logic of every documented endpoint already exists and is what the app runs today:

- the SQL functions and tables in `supabase/migrations/` (44 functions, 4 tables), and
- the Edge Functions in `supabase/functions/` (4 of them).

A route here does not repeat any of it. It validates the request, then makes **one call** to the
thing the reference documents, **with the caller's own token**, and passes the answer back
unchanged (`core/upstream.py`):

```python
    # The logic is admin.fn_set_organization_status: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "organizations/set-organization-status", body=body)
```

Why it is not rewritten in Python: a second copy of the posting, numbering, settlement and access
rules would drift from the first, and it would need a key that bypasses Row Level Security. This
service holds only the public key. Called as the user, the database decides exactly as it does for
the browser.

What each route does before it calls anything:

- **Headers.** `apikey` must be this service's own configured public key; any other key is
  refused, so nothing else can ever be sent on. `Authorization: Bearer …` is required on every
  route except the token route. `Content-Profile` or `Accept-Profile` must name the documented
  product area (`admin`, `wfo`, `mfin`).
- **Parameters.** The documented names, types and required flags are enforced. A missing required
  parameter is a `400`; so is an undocumented parameter on an RPC.
- **Table filters.** The documented filter must be `eq.` and one ID. A change or a removal passes
  on only that filter. A read passes on the whole query string, so the reference's other filters,
  `order`, `limit` and `offset` work.
- **`Prefer`.** Only `return=representation` or `return=minimal`, and only on table writes.
  `resolution=merge-duplicates`, which would turn a create into an overwrite, is refused.

What comes back:

- **The answer, unchanged**: same status, same JSON. Refusals from the database and Edge Functions
  are already in the reference's shapes (`{"code","details","hint","message"}` or `{"error"}`).
- **`502` or `504` when no answer came back.** The message says to check whether a change took
  effect before sending it again; a write that timed out may have completed. Nothing is retried.
- **One log line per call**: the endpoint, the status, the duration. Never a body, token or key.

Things to know:

- **Sign-in and refresh share `POST /auth/v1/token`**, told apart by `grant_type`, so 62 endpoints
  are 61 routes. Each grant sends on only its own fields.
- **The token is verified twice.** First here, before any route runs (`ai/security/auth.py`):
  signed by the project's Supabase Auth, for a signed-in user, not expired. A refused token
  costs no call. Then again by Supabase where it is used. See
  [`deploy/edge/README.md`](../deploy/edge/README.md).
- **Nested objects are typed from the reference's examples**, so an ID inside `p_header` must be a
  UUID and a date must be a date. An empty string in those places is a `400` here, where the
  database function would have treated it as "not set". Fields the examples do not show are
  passed on untouched.
- **Response models are for `/docs` only.** The answer is not reshaped or validated against them.
- **Supabase's sign-in rate limit is per IP address**, and every sign-in through this service
  arrives from this service's address. The edge layer limits sign-in per client IP instead
  (`deploy/edge/`).

## Run locally

```sh
cd backend
python3 -m venv .venv && .venv/bin/pip install -e ".[dev]"
cp .env.example .env        # fill SUPABASE_URL, SUPABASE_ANON_KEY, ANTHROPIC_API_KEY
.venv/bin/uvicorn --factory app.main:create_app --port 8000 --reload
```

In development, open `http://localhost:8000/docs` for every route, grouped as in the reference.
`/docs` and `/openapi.json` are not served when `AI_ENV` is anything else.

All three keys are needed to start, because the AI routes are part of the service. The app's
`VITE_AI_API_URL=http://localhost:8000` points the AI buttons at it, as before.

## Tests

```sh
.venv/bin/python -m pytest      # no network, no API key: a fake model and a mocked Supabase
```

- `tests/api/test_platform_api.py` checks, for every documented endpoint, that the documented request becomes exactly
  one call to the documented function, table, Edge Function or auth endpoint, with this service's
  key, the caller's token and the documented body; that the answer and any refusal come back
  unchanged; and that a request missing a header or parameter is refused before any call is made.
  Supabase is a mock in these tests.
- `tests/api/test_ai_*.py` drive the AI routes over HTTP; `tests/ai/` tests the tools and agents
  directly; `tests/security/` holds the JWT, guardrail and injection tests (Rule 6).

## Deploy (not done; needs the owner)

1. Build and push the image (`docker build -f backend/deploy/Dockerfile backend/`).
2. Fill the placeholders in [`deploy/service.yaml`](deploy/service.yaml) and apply it with
   `gcloud run services replace`.
3. Put the edge in front of it: [`deploy/edge/README.md`](../deploy/edge/README.md).

The service spec only accepts traffic through the load balancer, so step 3 is not optional.
