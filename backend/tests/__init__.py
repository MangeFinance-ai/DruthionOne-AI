"""
Mirrors app/:

  fakes.py     the shared stand-ins: settings, a fake model, a fake Supabase, a test signing key and token
  api/         the routes over HTTP: the AI routes (agent runs, chat, import, reports) and the documented platform API
  ai/          the tools and agents directly: drafting, money, remittance scoring, report proposals, registry parity
  security/    auth (JWT), guardrails, and the injection tests (Rule 6)
  models/      the Claude call
"""
