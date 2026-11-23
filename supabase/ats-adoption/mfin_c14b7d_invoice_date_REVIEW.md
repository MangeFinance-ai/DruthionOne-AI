# C14b-7d — the functions C14b-7a's VERIFY listed as still reading `invoice_date`

C14b-7a gave invoices and bills a `posting_date` (the GL date), separate from `invoice_date` (the document's own date).
Its VERIFY (query 4) lists every function that still names `invoice_date`. In production, run right after C14b-7a, it
listed 17. This file says, for each one, whether `invoice_date` is right there or the function should read `posting_date`.

Rule: `posting_date` wherever the date decides **the GL** — the journal date, which period a document counts in,
whether a document has posted by a date, the earliest date it can be reversed. `invoice_date` wherever it is **the
document's own date** — what the customer or vendor sees, document lists and statements, the due-date rule.

Bodies reviewed: the production bodies the test harness loads (md5-pinned, `live_c14b7_targets.sql`) for the create cores
and `post_pending_for_organization`; the latest repository bodies (all confirmed no-drift, C16_DRIFT #8/#11) for the rest.

| # | Function | Where it names `invoice_date` | Verdict |
|---|---|---|---|
| 1 | `fn_mfin_create_ar_invoice_core` | the INSERT column list (the document date from the payload) | **Right** — it writes the document date; the posting-date trigger fills `posting_date`. |
| 2 | `fn_mfin_create_ap_invoice_core` | same | **Right** — same. |
| 3 | `fn_mfin_post_pending_for_organization` | `order by` the date, to post unposted documents oldest first | **Right as is** — ordering only. Each document posts through `fn_mfin_post_document`, which uses `posting_date`; journal numbers come from the document number and batches from the journal date, so the loop order changes no result (C14b-7a decision D3). |
| 4 | `fn_mfin_list_collections` | the invoice list's "issue date" and its date filter | **Right** — a document list. |
| 5 | `fn_mfin_list_expenses` | the expense list's date, filter and order | **Right** — a document list. |
| 6 | `fn_mfin_void_ar_invoice` | (before C14b-7b) earliest void date | **Already `posting_date`** — changed by C14b-7b. Listed only because the VERIFY ran before C14b-7b was applied. |
| 7 | `fn_mfin_void_ap_invoice` | same | **Already `posting_date`** (C14b-7b). |
| 8 | `fn_mfin_create_ar_credit_note` | (before C14b-7b) earliest credit date | **Already `posting_date`** (C14b-7b). |
| 9 | `fn_mfin_create_ap_credit_note` | same | **Already `posting_date`** (C14b-7b). |
| 10 | `fn_mfin_document_header_guard` (trigger) | due date = invoice date + term days; due date ≥ invoice date | **Right** — the due-date rule is about the document's own dates. |
| 11 | `fn_mfin_customer_statement` (P4 / C9b) | statement lines and the opening balance by document date | **Right** — a customer-facing statement shows the invoice's own date. (Voids and credit notes are dated by their own dates/journals, unchanged.) |
| 12 | `fn_mfin_vendor_statement` (C9) | same, for bills | **Right** — vendor-facing. |
| 13 | `fn_mfin_guard_posting_date` (C14b-7a's trigger) | defaults `posting_date` to `invoice_date`; keeps an unposted one following it | **Right** — by design. |
| 14 | `fn_mfin_build_ar_invoice_render_model` | **production-only** (md5 `5c854b8a…`, LF) | **Right** — only displays the invoice and due dates (owner review, 2026-10-25). |
| 15 | `fn_mfin_rip_generate` | **production-only** (md5 `8b65abd0…`, LF) | **Right** — sets a proposal's invoice_date and its period (via `fn_mfin_rip_period_for_date`) before anything posts; posting goes through #17 (owner review). |
| 16 | `fn_mfin_update_recurring_invoice_proposal` | **production-only** (md5 `5ab2f99d…`, LF) | **Right** — same as #15: sets the proposal's date and period before posting (owner review). |
| 17 | `fn_mfin_post_recurring_invoice_proposal` | **production-only** (md5 `2989f2e0…`, LF) | **Right** — creates the invoice through `fn_mfin_create_ar_invoice` outside any import context, so C14b-7a's trigger sets `posting_date = invoice_date` (owner review). |

## Result (closed 2026-10-25)

- **None of the 17 functions must change. No C14b-7d file.**
- The 13 repository functions: reviewed here (above).
- The four production-only functions (14–17) come from five migrations applied to production on 2026-10-25
  (`20261025052021`–`20261025055225`), which are not in this repository. The owner read their bodies directly (read-only) on
  2026-10-25; none chooses a GL date or period from `invoice_date` in a way that conflicts with C14b-7a. Recorded in
  `live-snapshots/C16_DRIFT.md` (#14–17).
- Unrelated to `invoice_date`, carried to C16 as **C16-1**: the create cores take `accountingPeriodId` from the payload and
  check only that it has a fiscal year — not that it covers the document's posting date.
