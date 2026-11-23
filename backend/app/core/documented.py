"""
The API reference, as data: core/documented_endpoints.json holds one entry for each of
the 62 endpoints at https://druthion-one-docs.netlify.app/apis/overview — its method and
path, required permission, example request, sample response and the error messages the
reference lists.

Three things read it:

  `documented(endpoint)`   gives a route its documented success status, sample response and
                           error descriptions, so /docs shows what the reference shows.
  core/upstream.forward    takes the method, path and product area it calls from here.
  tests/api/               checks that every documented endpoint has a route that calls it.
"""

import json
from functools import lru_cache
from pathlib import Path
from typing import Any

MANIFEST_PATH = Path(__file__).resolve().parent / "documented_endpoints.json"


@lru_cache
def manifest() -> dict[str, dict[str, Any]]:
    """Every documented endpoint, keyed by its reference id (`organizations/set-organization-status`)."""
    entries = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    return {entry["id"]: entry for entry in entries}


def documented(*endpoints: str) -> dict[str, Any]:
    """
    Decorator keyword arguments for a route: `@router.post(path, **documented("group/name"))`.

    More than one id means one route serves several documented endpoints (POST
    /auth/v1/token is both sign-in and refresh): the first id supplies the status and sample.
    """
    entries = [manifest()[endpoint] for endpoint in endpoints]
    first = entries[0]
    status = first["success_status"]
    success: dict[str, Any] = {"description": first.get("success_note") or "Success"}
    if "sample" in first and status != 204:
        success["content"] = {"application/json": {"example": first["sample"]}}
    responses: dict[int | str, dict[str, Any]] = {status: success}
    for entry in entries:
        for row in entry["error_responses"]:
            responses.setdefault(row["status"], {"description": row["text"]})
    responses.setdefault(502, {"description": "No answer came back from the service."})
    return {"status_code": status, "responses": responses}
