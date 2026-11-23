"""
Authentication: request and response models for app/api/routes/platform/authentication.py.

Request models carry the parameter names, types and required flags the API reference
documents; a request is validated against them before anything is called. Response models
are the top level of the reference's sample response, with every field optional. They are
what /docs shows; the answer itself is passed back as the database or function returned it.
"""

from typing import Any

from pydantic import BaseModel, ConfigDict, Field


class TokenRequest(BaseModel):
    """Body of POST /auth/v1/token. Which fields are needed depends on `grant_type`."""

    model_config = ConfigDict(extra="forbid")

    email: str | None = Field(default=None, description="The account's sign-in email.")
    password: str | None = Field(default=None, description="The account's password.")
    refresh_token: str | None = Field(default=None, description="The refresh token from your last sign-in or refresh.")


class TokenResponse(BaseModel):
    """Shape taken from the reference's sample responses for sign-in and refresh; every field is optional."""

    model_config = ConfigDict(extra="allow")

    access_token: str | None = None
    token_type: str | None = None
    expires_in: int | None = None
    refresh_token: str | None = None
    user: dict[str, Any] | None = None


class CurrentAccountResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    id: str | None = None
    email: str | None = None
    app_metadata: dict[str, Any] | None = None


class ReplaceTemporaryPasswordRequest(BaseModel):
    """Body of POST /functions/v1/change-own-password. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    password: str = Field(..., description="The new password. At least 6 characters, including a letter and a number.")


class ReplaceTemporaryPasswordResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    success: bool | None = None
