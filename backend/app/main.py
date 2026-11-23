"""
The Druthion One backend: one FastAPI app that serves

  the documented API   app/api/   /auth/v1, /rest/v1, /functions/v1   each route calls what it documents, as the user
  the AI routes        app/ai/    /ai                                  agents, extraction, proposals, guardrails

Run it with `uvicorn --factory app.main:create_app`. This file only assembles: routers,
the resources the AI routes need, CORS, and one error shape per path family.
"""

from collections.abc import Callable
from contextlib import asynccontextmanager
from datetime import date

import httpx
from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse

from .ai.agents.catalog import AgentSpec
from .ai.agents.executor import ChatEngine
from .ai.security.guardrails import DEFAULT_POLICY, Policy
from .models.llm import StructuredModel
from .core.resources import ai_resources
from .api.routes import build_ai_router
from .api.middleware import install_body_limit
from .api.middleware import invalid_request_response as ai_invalid_request_response
from .api.routes.platform import DOCUMENTED_ROUTERS
from .core.config import Settings, get_settings
from .core.errors import ApiError, api_error_response, invalid_request_response
from .ai.security.auth import SupabaseJwtVerifier


def create_app(
    settings: Settings | None = None,
    *,
    model: StructuredModel | None = None,
    http: httpx.AsyncClient | None = None,
    agents: dict[str, AgentSpec] | None = None,
    chat: ChatEngine | None = None,
    today: Callable[[], date] | None = None,
    policy: Policy = DEFAULT_POLICY,
    jwt_verifier: SupabaseJwtVerifier | None = None,
) -> FastAPI:
    """
    The app factory. Production passes nothing: everything comes from the environment
    (core/config.py). Tests pass a fake model and a mocked HTTP client. The keyword
    arguments are the AI routes' (see app/api/routes/__init__.py); the documented API takes none.
    """
    settings = settings or get_settings()
    settings.validate_for_startup()

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        async with ai_resources(app, settings, model=model, http=http, jwt_verifier=jwt_verifier):
            yield

    # ⚠️ /docs ONLY IN DEVELOPMENT. The OpenAPI document lists every route and parameter:
    #    useful while building against the service, and nothing a production deployment
    #    should publish.
    browsable = settings.environment == "development"
    app = FastAPI(
        title="Druthion One API",
        summary="The documented Druthion One API and the AI routes.",
        lifespan=lifespan,
        docs_url="/docs" if browsable else None,
        redoc_url=None,
        openapi_url="/openapi.json" if browsable else None,
    )
    # What core/dependencies.py and core/upstream.py read: the project address and its public key.
    app.state.settings = settings
    app.add_middleware(
        CORSMiddleware,
        allow_origins=settings.origins,
        allow_methods=["GET", "POST", "PATCH", "DELETE"],
        allow_headers=["Authorization", "Content-Type", "apikey", "Content-Profile", "Accept-Profile", "Prefer"],
        max_age=600,
    )
    install_body_limit(app, settings)

    @app.exception_handler(ApiError)
    async def api_error(request: Request, exc: ApiError) -> JSONResponse:
        return api_error_response(request, exc)

    @app.exception_handler(RequestValidationError)
    async def invalid_request(request: Request, exc: RequestValidationError) -> JSONResponse:
        # One handler, two contracts: the AI routes answer in the error registry's shape,
        # the documented API in the API reference's.
        if request.url.path.startswith("/ai/"):
            return ai_invalid_request_response()
        return invalid_request_response(request, exc)

    @app.get("/health", tags=["Service"], summary="Liveness check")
    async def health() -> dict[str, bool]:
        return {"ok": True}

    for router in DOCUMENTED_ROUTERS:
        app.include_router(router)
    app.include_router(build_ai_router(settings, agents=agents, chat=chat, today=today, policy=policy))
    return app
