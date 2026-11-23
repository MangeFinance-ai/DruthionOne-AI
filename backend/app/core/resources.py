"""
What the routes read from `request.app.state`, opened once per app in its lifespan: the HTTP
client every Supabase call goes through, the JWT verifier, and the model.
"""

from contextlib import asynccontextmanager

import httpx
from fastapi import FastAPI

from ..ai.security.auth import SupabaseJwtVerifier
from ..ai.security.guardrails import GuardedModel
from ..models.llm import ClaudeModel, StructuredModel
from .config import Settings


@asynccontextmanager
async def ai_resources(
    app: FastAPI,
    settings: Settings,
    *,
    model: StructuredModel | None = None,
    http: httpx.AsyncClient | None = None,
    jwt_verifier: SupabaseJwtVerifier | None = None,
):
    """
    What the routes read from `request.app.state`: the HTTP client every database call goes
    through, the edge's JWT verifier, and the model. Whichever app serves the routes — the
    whole backend (app/main.py) or the AI routes on their own (`create_app` below) — opens
    this in its lifespan; the documented API uses the client and the verifier too. Tests
    pass a fake model, a mocked HTTP client and a verifier with a test key.
    """
    app.state.http = http or httpx.AsyncClient(timeout=20.0)
    app.state.jwt_verifier = jwt_verifier or SupabaseJwtVerifier(settings, app.state.http)
    # Guarded whichever model it is, so a test's fake stands behind the same check.
    app.state.model = GuardedModel(model or ClaudeModel(settings))
    try:
        yield
    finally:
        if http is None:
            await app.state.http.aclose()
