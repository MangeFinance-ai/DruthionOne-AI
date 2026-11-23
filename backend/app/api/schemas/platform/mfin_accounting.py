"""
MFIN accounting and reports: request and response models for app/api/routes/platform/mfin_accounting.py.

Request models carry the parameter names, types and required flags the API reference
documents; a request is validated against them before anything is called. Response models
are the top level of the reference's sample response, with every field optional. They are
what /docs shows; the answer itself is passed back as the database or function returned it.
"""

from datetime import date
from typing import Any

from pydantic import BaseModel, ConfigDict, Field


class ListJournalEntriesQuery(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    search: str | None = None
    dateFrom: date | None = None
    dateTo: date | None = None
    page: int | None = None
    pageSize: int | None = None


class ListJournalEntriesRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_mfin_list_journal_entries. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_query: ListJournalEntriesQuery | None = Field(default=None, description="Optional: search, dateFrom, dateTo, partyId, sortDir, page, pageSize.")


class ListJournalEntriesResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    rows: list[dict[str, Any]] | None = None
    total: int | None = None
    page: int | None = None
    pageSize: int | None = None
    currency: str | None = None


class GeneralLedgerQuery(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    search: str | None = None
    dateFrom: date | None = None
    dateTo: date | None = None
    page: int | None = None
    pageSize: int | None = None


class GeneralLedgerRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_mfin_general_ledger. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_query: GeneralLedgerQuery | None = Field(default=None, description="Optional: search, dateFrom, dateTo, partyId, sortDir, page, pageSize.")


class GeneralLedgerResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    rows: list[dict[str, Any]] | None = None
    total: int | None = None
    page: int | None = None
    pageSize: int | None = None
    currency: str | None = None


class RunReportQuery(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    asOf: date | None = None
    bookCode: str | None = None


class RunReportRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_mfin_run_report. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_report_key: str = Field(..., description="trial-balance, balance-sheet, income-statement, ar-aging, ap-aging or project-margin.", examples=["trial-balance"])
    p_query: RunReportQuery | None = Field(default=None, description="Optional: asOf, dateFrom, dateTo, bookCode, periodCode.")


class RunReportResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    columns: list[Any] | None = None
    rows: list[Any] | None = None
    caption: str | None = None
    currency: str | None = None
