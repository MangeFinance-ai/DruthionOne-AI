"""
Who owns a conversation. Today that is the conversation's key; when conversations move to a
Postgres checkpointer (memory/checkpointer.py, not built), the store keys them the same way.
"""

from ..security.identity import Caller


def thread_key(caller: Caller, conversation_id: str) -> str:
    """
    The only name an engine may store or load a conversation under.

    ⚠️ BUILT FROM THE VERIFIED CALLER, NOT FROM THE REQUEST ALONE. The organization and the
       user come from the database (identity.resolve_caller); only the last part is the
       client's. So a conversation id copied from someone else — or from the same person's
       session in another organization — addresses a different, empty thread. No lookup
       has to remember to check ownership, because there is no key that crosses it.
    """
    return f"{caller.organization_id}:{caller.auth_user_id}:{conversation_id.lower()}"
