from dataclasses import dataclass
from typing import Any


@dataclass(frozen=True)
class RegisteredError:
    """
    One row of the platform error registry, as the browser will see it.

    ⚠️ THE WORDING IS COPIED, NOT WRITTEN. `user_message` for every code below is the
       registry's own text (supabase/ats-adoption/admin_01_app_error_registry_PROPOSED.sql,
       and admin_02_ai_file_consent_error_code_PROPOSED.sql for MFIN-8007). The browser's
       `useAgentExecution` sorts a failure by the code's suffix (-1003/-8001 → permission
       denied, -8002 → rate limited, -8005 → no evidence) and `parseAppError` treats only
       -8002/-8003/-9001 as retryable, so a code here decides which state the drawer shows.
    """

    code: str | None
    message: str
    status: int


NOT_SIGNED_IN = RegisteredError("ROOT-1001", "Your session has expired or you are not signed in.", 401)
NO_ORGANIZATION = RegisteredError("ROOT-2002", "No active organization is selected for this session.", 409)
NOT_AVAILABLE = RegisteredError("MFIN-8001", "This AI action is not available for your role.", 403)
RATE_LIMITED = RegisteredError("MFIN-8002", "Too many AI requests — please wait a moment.", 429)
RUN_LIMIT = RegisteredError("MFIN-8003", "This AI run hit its processing limit.", 422)
NO_EVIDENCE = RegisteredError("MFIN-8005", "The assistant found no supporting evidence for this question.", 404)
FILE_CONSENT_REQUIRED = RegisteredError("MFIN-8007", "Reading a file with AI needs your consent for that file.", 400)
FILE_TOO_LARGE = RegisteredError("MFIN-7001", "This file exceeds the allowed size.", 413)
FILE_TYPE_NOT_ALLOWED = RegisteredError("MFIN-7002", "This file type is not allowed.", 415)
SYSTEM = RegisteredError("MFIN-9001", "Something went wrong on our side. Nothing was saved.", 502)

# Not registry codes: plain request problems the screen prevents in normal use.
FILE_REQUIRED = RegisteredError(None, "Choose a remittance file to read.", 400)
INVALID_REQUEST = RegisteredError(None, "The request was not valid.", 422)
# Chat has no engine behind it in this deployment (ai/agents/executor.py). Not MFIN-8001: that code says
# "not available for your role", which would send the person to an administrator for a
# grant that cannot help.
CHAT_NOT_CONFIGURED = RegisteredError(None, "The assistant chat is not available in this deployment yet.", 503)
NO_PENDING_ACTION = RegisteredError(None, "There is nothing waiting for your decision in this conversation.", 404)


class AgentError(Exception):
    """A run that ends in a registered error. `reason` is for the audit log only."""

    def __init__(self, error: RegisteredError, reason: str = ""):
        super().__init__(error.message)
        self.error = error
        self.reason = reason or error.code or "request"


def error_body(error: RegisteredError) -> dict[str, Any]:
    """
    The wire shape `parseAppError` reads: `[CODE] message` plus `hint: CODE`, exactly
    what a raise through admin.fn_app_raise carries. Uncoded errors are just a message.
    """
    if error.code is None:
        return {"error": {"code": None, "message": error.message}}
    return {"error": {"code": error.code, "message": f"[{error.code}] {error.message}", "hint": error.code}}
