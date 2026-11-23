"""
The audit line: one JSON line per AI request — who, which agent, which record, file hash,
tokens, outcome, duration. Never the question, the draft, the file or a figure (rule 7).
core/dependencies.py (Gateway.respond) writes it; the durable table
app_audit.ai_action_log is not built yet.
"""

import logging

audit_log = logging.getLogger("ai_service.audit")
if not audit_log.handlers:
    # Its own handler so the audit line is written whatever the server's log config is.
    _handler = logging.StreamHandler()
    _handler.setFormatter(logging.Formatter("%(message)s"))
    audit_log.addHandler(_handler)
    audit_log.setLevel(logging.INFO)
    audit_log.propagate = False
