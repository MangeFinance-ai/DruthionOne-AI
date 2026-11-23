"""
Error responses for the documented API (app/api/), in the two shapes the API reference
describes (https://druthion-one-docs.netlify.app/apis/get-started/errors):

  most endpoints          {"code": "...", "details": ..., "hint": ..., "message": "..."}
  /functions/v1/ endpoints {"error": "..."}

The AI routes (app/ai/) have their own registry-coded shape and do not use this module.
"""

from typing import Any

from fastapi import Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse


class ApiError(Exception):
    """A refusal from a documented endpoint. Rendered by `api_error_response` in the shape its path uses."""

    def __init__(self, status: int, message: str, *, code: str, details: Any = None, hint: str | None = None):
        super().__init__(message)
        self.status = status
        self.message = message
        self.code = code
        self.details = details
        self.hint = hint


def is_function_path(path: str) -> bool:
    return path.startswith("/functions/v1/")


def error_body(path: str, message: str, *, code: str, details: Any = None, hint: str | None = None) -> dict[str, Any]:
    if is_function_path(path):
        return {"error": message}
    return {"code": code, "details": details, "hint": hint, "message": message}


def api_error_response(request: Request, exc: ApiError) -> JSONResponse:
    body = error_body(request.url.path, exc.message, code=exc.code, details=exc.details, hint=exc.hint)
    return JSONResponse(body, status_code=exc.status)


def invalid_request_response(request: Request, exc: RequestValidationError) -> JSONResponse:
    """
    A request that does not fit the route's declared parameters: 400, as the reference
    documents for "the request was not accepted". `details` names the first parameter at
    fault (its location and the reason), never the value that was sent.
    """
    first = exc.errors()[0] if exc.errors() else {}
    where = ".".join(str(part) for part in first.get("loc", ()))
    details = f"{where}: {first.get('msg', 'invalid')}" if where else None
    body = error_body(
        request.url.path,
        "The request was not accepted. Check the parameter names and values.",
        code="INVALID_REQUEST",
        details=details,
    )
    return JSONResponse(body, status_code=400)
