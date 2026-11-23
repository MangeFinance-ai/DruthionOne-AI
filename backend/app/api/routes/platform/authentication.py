"""
Authentication — 5 documented endpoints.

Sign in, keep your session alive and get the token every other call needs.
Reference: https://druthion-one-docs.netlify.app/apis/authentication

  POST   /auth/v1/token?grant_type=password       Sign in and get a token
  POST   /auth/v1/token?grant_type=refresh_token  Refresh your token
  GET    /auth/v1/user                            Get the signed-in account
  POST   /auth/v1/logout                          Sign out
  POST   /functions/v1/change-own-password        Replace a temporary password

This module   the routes above; each one validates its request and calls what it documents, as the user
app/api/schemas/platform/authentication.py  the request models those routes validate with, and the response shapes shown in /docs

Authentication: the routes. Sign in, keep your session alive and get the token every other call needs.

Every route takes the `apikey` header. Every route except POST /auth/v1/token also takes the access token.

Each route validates its request against the reference, then calls what the reference
documents for it — a database function, a table, an Edge Function or Supabase Auth — as the
signed-in user, and returns that answer unchanged (core/upstream.py). The business logic is
the SQL and the Edge Functions the app already runs; none of it is repeated here.
"""

from typing import Annotated, Literal

from fastapi import APIRouter, Depends, Query, Request, Response

from ....core.documented import documented
from ....core.errors import ApiError
from ....core.dependencies import require_access_token, require_api_key
from ....core.upstream import forward
from ...schemas.platform.authentication import (
    CurrentAccountResponse,
    ReplaceTemporaryPasswordRequest,
    ReplaceTemporaryPasswordResponse,
    TokenRequest,
    TokenResponse,
)

router = APIRouter(tags=["Authentication"], dependencies=[Depends(require_api_key)])


@router.post(
    "/auth/v1/token",
    operation_id="authentication_token",
    summary="Sign in and get a token, or refresh your token",
    response_model=TokenResponse,
    **documented("authentication/sign-in", "authentication/refresh-token"),
)
async def issue_token(
    request: Request,
    body: TokenRequest,
    grant_type: Annotated[Literal["password", "refresh_token"], Query(description="`password` to sign in with an email and password; `refresh_token` to get a new access token without signing in again.")],
) -> Response:
    """
    Exchange an email and password for an access token. Send that token with every other request.
    With `grant_type=refresh_token`: Get a new access token without signing in again.

    The one route that takes no access token: it is how you get one.
    Reference: https://druthion-one-docs.netlify.app/apis/authentication/sign-in
    Reference: https://druthion-one-docs.netlify.app/apis/authentication/refresh-token
    """
    # The fields must match the grant: this is the request's shape, not business logic.
    if grant_type == "password" and not (body.email and body.password):
        raise ApiError(400, "An email and a password are required to sign in.", code="INVALID_REQUEST")
    if grant_type == "refresh_token" and not body.refresh_token:
        raise ApiError(400, "A refresh token is required.", code="INVALID_REQUEST")
    # The logic is Supabase Auth's own token endpoint. Only the fields this grant uses are sent on.
    if grant_type == "password":
        return await forward(request, "authentication/sign-in", body={"email": body.email, "password": body.password}, query=[("grant_type", grant_type)])
    return await forward(request, "authentication/refresh-token", body={"refresh_token": body.refresh_token}, query=[("grant_type", grant_type)])


@router.get(
    "/auth/v1/user",
    operation_id="authentication_current_account",
    summary="Get the signed-in account",
    response_model=CurrentAccountResponse,
    dependencies=[Depends(require_access_token)],
    **documented("authentication/current-account"),
)
async def current_account(
    request: Request,
) -> Response:
    """
    Confirm which account a token belongs to.

    Reference: https://druthion-one-docs.netlify.app/apis/authentication/current-account
    """
    # The logic is Supabase Auth GET /auth/v1/user: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "authentication/current-account")


@router.post(
    "/auth/v1/logout",
    operation_id="authentication_sign_out",
    summary="Sign out",
    response_model=None,
    dependencies=[Depends(require_access_token)],
    **documented("authentication/sign-out"),
)
async def sign_out(
    request: Request,
) -> Response:
    """
    End the session that this token belongs to.

    Reference: https://druthion-one-docs.netlify.app/apis/authentication/sign-out
    """
    # The logic is Supabase Auth POST /auth/v1/logout: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "authentication/sign-out")


@router.post(
    "/functions/v1/change-own-password",
    operation_id="authentication_replace_temporary_password",
    summary="Replace a temporary password",
    response_model=ReplaceTemporaryPasswordResponse,
    dependencies=[Depends(require_access_token)],
    **documented("authentication/replace-temporary-password"),
)
async def replace_temporary_password(
    request: Request,
    body: ReplaceTemporaryPasswordRequest,
) -> Response:
    """
    A new account must replace its temporary password before any other call will work.

    Reference: https://druthion-one-docs.netlify.app/apis/authentication/replace-temporary-password
    """
    # The logic is Edge Function change-own-password: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "authentication/replace-temporary-password", body=body)
