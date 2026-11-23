from collections.abc import Sequence
from typing import Any

import httpx

from ...core.config import Settings
from ..security.guardrails import DEFAULT_POLICY, Policy

Params = dict[str, str] | Sequence[tuple[str, str]]


class DataAccessError(Exception):
    """A read the database refused or could not answer. Never shown to the user as-is."""

    def __init__(self, status: int, code: str | None):
        super().__init__(f"PostgREST {status} {code or ''}".strip())
        self.status = status
        self.code = code


class UserSupabase:
    """
    PostgREST access AS THE SIGNED-IN USER.

    ⚠️ Every request carries the user's own access token. The anon key is only the
       project's public API key — it identifies the project, not a role. So this client
       sees precisely what the browser could, no more: RLS, the active-organization
       context and the admin.fn_* privilege checks all apply unchanged.

    ⚠️ READ-ONLY BY CONSTRUCTION. There is a select and an rpc, and the only RPCs this
       service names are the identity read and the privilege check (see identity.py and
       rbac.py). No agent writes; tests assert no request here is anything but a GET or
       one of those two POSTs.

    ⚠️ AND NOW BY ENFORCEMENT, NOT ONLY BY CONVENTION. `rpc` asks the guardrail policy
       before it builds a request (guardrails.Policy.check_rpc): a function that is not
       listed is never called, and one listed as a write is called only when this client
       was opened for an approved decision (`approved_write`, set in exactly one place —
       the decision route in api/routes/chat.py). There is no insert, update or delete method here,
       and tests/security/test_guardrails.py fails if one appears.

    Schemas are passed explicitly (Accept-Profile / Content-Profile), mirroring
    src/lib/db.ts, which is the frontend's one place that knows which schema owns what.
    """

    def __init__(
        self,
        settings: Settings,
        access_token: str,
        client: httpx.AsyncClient,
        *,
        policy: Policy = DEFAULT_POLICY,
        approved_write: bool = False,
    ):
        self._base = settings.supabase_url.rstrip("/")
        self._anon = settings.supabase_anon_key
        self._token = access_token
        self._client = client
        self._policy = policy
        self._approved_write = approved_write

    def _headers(self, schema: str, write_profile: bool) -> dict[str, str]:
        headers = {"apikey": self._anon, "Authorization": f"Bearer {self._token}", "Accept-Profile": schema}
        if write_profile:
            headers["Content-Profile"] = schema
        return headers

    async def rpc(self, schema: str, function: str, args: dict[str, Any] | None = None) -> Any:
        self._policy.check_rpc(schema, function, approved_write=self._approved_write)
        # RPCs are POSTs even when they only read; Content-Profile selects the schema for them.
        response = await self._client.post(
            f"{self._base}/rest/v1/rpc/{function}", json=args or {}, headers=self._headers(schema, write_profile=True)
        )
        return self._parse(response)

    async def select(self, schema: str, table: str, params: Params) -> list[dict[str, Any]]:
        response = await self._client.get(
            f"{self._base}/rest/v1/{table}", params=params, headers=self._headers(schema, write_profile=False)
        )
        rows = self._parse(response)
        return rows if isinstance(rows, list) else []

    async def get_auth_user(self) -> dict[str, Any] | None:
        """Validates the access token with Supabase Auth itself. None means "not signed in"."""
        response = await self._client.get(
            f"{self._base}/auth/v1/user", headers={"apikey": self._anon, "Authorization": f"Bearer {self._token}"}
        )
        if response.status_code != 200:
            return None
        return response.json()

    @staticmethod
    def _parse(response: httpx.Response) -> Any:
        if response.status_code >= 400:
            code = None
            try:
                code = response.json().get("code")
            except (ValueError, AttributeError):
                pass
            raise DataAccessError(response.status_code, code)
        if not response.content:
            return None
        return response.json()
