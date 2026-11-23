"""
Who you are, what you may do, and what the model can never cause.

  auth.py        the JWT check: a token Supabase Auth issued, for a signed-in user, still valid
  identity.py    the caller and active organization, from the database with the user's own token
  rbac.py        interface-privilege checks, one interface per check; any error is "no"
  guardrails.py  untrusted text, the call policy (no send/post/pay), the guarded model

Not built yet: pii.py (DENY_COLUMNS and redaction before a model call).
Auth says who you are; RBAC says what you may do; the database decides, not Python.
"""
