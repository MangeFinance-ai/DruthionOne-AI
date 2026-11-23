"""
Middleware and the shared error handlers' bodies.

  install_body_limit         refuses a body larger than the largest file a run accepts, before it is read
  invalid_request_response   how a request failing validation is answered on every /ai/ route

CORS is installed in main.py. The document's request-id header and edge-secret check are not built.
"""

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

from ..core.config import Settings
from ..core.registry_errors import FILE_TOO_LARGE, INVALID_REQUEST, error_body


def max_body_bytes(settings: Settings) -> int:
    # The largest JSON body a run can need: the base64 file plus a little for the rest.
    return (settings.max_file_bytes * 4) // 3 + 64 * 1024


def install_body_limit(app: FastAPI, settings: Settings) -> None:
    max_body = max_body_bytes(settings)

    @app.middleware("http")
    async def refuse_oversized_bodies(request: Request, call_next):
        # Before the body is read, so an oversized upload is never buffered.
        length = request.headers.get("content-length")
        if length and length.isdigit() and int(length) > max_body:
            return JSONResponse(error_body(FILE_TOO_LARGE), status_code=FILE_TOO_LARGE.status)
        return await call_next(request)


def invalid_request_response() -> JSONResponse:
    """How a request that fails validation is answered on every /ai/* route."""
    return JSONResponse(error_body(INVALID_REQUEST), status_code=INVALID_REQUEST.status)
