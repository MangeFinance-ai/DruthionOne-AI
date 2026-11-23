"""
MFIN accounting and reports — 3 documented endpoints.

Read journal entries and the general ledger, and run financial reports.
Reference: https://druthion-one-docs.netlify.app/apis/accounting

  POST   /rest/v1/rpc/fn_mfin_list_journal_entries  List journal entries
  POST   /rest/v1/rpc/fn_mfin_general_ledger        Read the general ledger
  POST   /rest/v1/rpc/fn_mfin_run_report            Run a financial report

This module   the routes above; each one validates its request and calls what it documents, as the user
app/api/schemas/platform/mfin_accounting.py  the request models those routes validate with, and the response shapes shown in /docs

MFIN accounting and reports: the routes. Read journal entries and the general ledger, and run financial reports.

Every route takes the `apikey` header and the access token (core/dependencies.py).

Each route validates its request against the reference, then calls what the reference
documents for it — a database function, a table, an Edge Function or Supabase Auth — as the
signed-in user, and returns that answer unchanged (core/upstream.py). The business logic is
the SQL and the Edge Functions the app already runs; none of it is repeated here.
"""

from fastapi import APIRouter, Depends, Request, Response

from ....core.documented import documented
from ....core.dependencies import require_access_token, require_api_key, rpc_profile
from ....core.upstream import forward
from ...schemas.platform.mfin_accounting import (
    GeneralLedgerRequest,
    GeneralLedgerResponse,
    ListJournalEntriesRequest,
    ListJournalEntriesResponse,
    RunReportRequest,
    RunReportResponse,
)

router = APIRouter(tags=["MFIN accounting and reports"], dependencies=[Depends(require_api_key), Depends(require_access_token)])


@router.post(
    "/rest/v1/rpc/fn_mfin_list_journal_entries",
    operation_id="mfin_accounting_list_journal_entries",
    summary="List journal entries",
    response_model=ListJournalEntriesResponse,
    dependencies=[Depends(rpc_profile("mfin"))],
    **documented("accounting/list-journal-entries"),
)
async def list_journal_entries(
    request: Request,
    body: ListJournalEntriesRequest,
) -> Response:
    """
    Search journal entries, one page at a time.

    Requires: Journal Entries: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/accounting/list-journal-entries
    """
    # The logic is mfin.fn_mfin_list_journal_entries: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "accounting/list-journal-entries", body=body)


@router.post(
    "/rest/v1/rpc/fn_mfin_general_ledger",
    operation_id="mfin_accounting_general_ledger",
    summary="Read the general ledger",
    response_model=GeneralLedgerResponse,
    dependencies=[Depends(rpc_profile("mfin"))],
    **documented("accounting/general-ledger"),
)
async def general_ledger(
    request: Request,
    body: GeneralLedgerRequest,
) -> Response:
    """
    Read posted ledger lines with running balances, one page at a time.

    Requires: General Ledger: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/accounting/general-ledger
    """
    # The logic is mfin.fn_mfin_general_ledger: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "accounting/general-ledger", body=body)


@router.post(
    "/rest/v1/rpc/fn_mfin_run_report",
    operation_id="mfin_accounting_run_report",
    summary="Run a financial report",
    response_model=RunReportResponse,
    dependencies=[Depends(rpc_profile("mfin"))],
    **documented("accounting/run-report"),
)
async def run_report(
    request: Request,
    body: RunReportRequest,
) -> Response:
    """
    Run the trial balance, balance sheet, income statement, AR aging, AP aging or project margin report.

    Requires: Reports: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/accounting/run-report
    """
    # The logic is mfin.fn_mfin_run_report: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "accounting/run-report", body=body)
