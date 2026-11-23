"""
  audit.py   one JSON line per AI request; never prompt text, document text or figures

Not built yet: logger.py (shared JSON logging with a request id — today audit.py and
core/upstream.py each set up their own line), tracing.py (LangSmith), cost.py (tokens and
budget per organization per day), and the durable app_audit.ai_action_log table.
"""
