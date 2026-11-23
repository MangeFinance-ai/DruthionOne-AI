"""
App-wide settings and the plumbing every route shares. Nothing domain-specific lives here.

  config.py                   Settings, read from the environment (backend/.env locally)
  dependencies.py             per-request checks: the documented API's headers (apikey, Authorization, profile)
                              and the AI routes' Gateway (token, caller, rate limit, error mapping, audit line)
  resources.py                what app.state holds: the HTTP client, the JWT verifier, the model
  ratelimit.py                per-user requests per minute
  errors.py                   the documented API's two error shapes
  registry_errors.py          the AI routes' registry-coded errors (MFIN-8001, ROOT-1001, ...)
  documented.py               the API reference as data, and documented(...) for a route's /docs entry
  documented_endpoints.json   that reference: one entry per documented endpoint
  upstream.py                 forward(...): how every documented route does its work, as the signed-in user

Not built yet: database.py (an async Postgres session and the checkpointer schema), which arrives
with memory/checkpointer.py.
"""
