# C16 — security-review checklist and production-vs-repository drift

This file is the C16 security review's checklist, plus the running list of drift between production and the repository.
- Tick an item only when it is closed. Write the evidence on the line: a commit, a query result, or the owner's
  confirmation with its date.
- md5 means `md5(pg_proc.prosrc)`.
- Nothing listed here has been changed in production by this session.

Production state the review assumes (owner, 2026-10-25):
- Applied: C10, C2b, C13, C10b, C13b, C14, C14c, C14b-1, -0, -2, -3, -4, -5, -1s, -7a, -7b, -7c, -6f; C16-1, C16-2, C16-3, C16-4, C16-5, C14b-6 (2026-10-25).
- On hold: C14b-6.

## A. Production-only functions (exist live; no repository file defines them)

Each one runs in production without review or tests. For each: get `pg_get_functiondef`, decide whether to keep it, then
either record it in a migration as live or drop it after checking its callers. Review its grants
(`has_function_privilege('authenticated', …)`), SECURITY DEFINER and search_path, and that it rechecks organization,
password guard and privilege.

- [ ] **A1** `mfin.fn_mfin_is_active_app_user()`.
  - Body: `SELECT admin.fn_auth_user_is_active(auth.uid());`, md5 `efee07ed6c8d21c424d90e6e2a4adff3` (LF).
  - Dropped in the repository by `20261007220000`. See drift #1.
- [ ] **A2** `mfin.fn_mfin_import_bank_statement`, md5 `6a55502f…`. See drift #7.
- [ ] **A3** `fn_mfin_build_ar_invoice_render_model` (`5c854b8a…`). invoice_date use reviewed: display only.
  - Listed by C14b-7a's VERIFY as reading `invoice_date`.
  - Fetch with `mfin_c14b7d_production_only_bodies_QUERY.sql`.
- [ ] **A4** `fn_mfin_rip_generate` (`8b65abd0…`). invoice_date use reviewed: proposal date and period only.
- [ ] **A5** `fn_mfin_update_recurring_invoice_proposal` (`5ab2f99d…`). invoice_date use reviewed: as A4.
- [ ] **A6** `fn_mfin_post_recurring_invoice_proposal`.
  - (`2989f2e0…`) invoice_date use reviewed: creates through `fn_mfin_create_ar_invoice` outside import, so
    `posting_date = invoice_date`. No C14b-7d (`mfin_c14b7d_invoice_date_REVIEW.md`).
- [ ] **A3–A6 source:** five production migrations `20261025052021`–`20261025055225` (2026-10-25) are not in this repository. Bring them in so these four are no longer production-only.
- [ ] **A7** A complete inventory: every `mfin` / `admin` function in production that no repository file defines.
  - A3–A6 were found only because a VERIFY happened to list them. Run once, read-only, and add every hit here:

  ```sql
  select p.oid::regprocedure, md5(p.prosrc), p.prosecdef,
         has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute
  from pg_proc p where p.pronamespace in ('mfin'::regnamespace, 'admin'::regnamespace) order by 1;
  ```

  Compare it against the names defined under `supabase/migrations/` and the applied `ats-adoption/` files.

## B. Drift entries (production vs repository)

| # | Object | Production | Repository | Status |
|---|---|---|---|---|
| 1 | `mfin.fn_mfin_is_active_app_user()` | **exists**, md5 `efee07ed6c8d21c424d90e6e2a4adff3` (LF). Body: `SELECT admin.fn_auth_user_is_active(auth.uid());` (reconstructed exactly from the md5; attributes still to confirm from `pg_get_functiondef`) | last defined by `20260913100000` (reads `admin.app_user`); **dropped** by `20261007220000_legacy_function_cleanup.sql`; no file re-creates it | **Open: production-only** (A1). C16 should either record a migration that creates it as live, or drop it with its callers checked. The C10b / C13 / C14 / C14c / C14b TESTs no longer call it (they use `admin.fn_session_account_usable()`). |
| 2 | `admin.fn_auth_user_is_active(uuid)` | exists (called by #1); md5 not yet confirmed | `20261007130000_uuid_native_foundation.sql`: `select admin.fn_auth_account_usable(p_auth_user_id)`, md5 `a4f8acf9cd2143006c97a97c6cb6d765` | **Open: confirm md5.** Listed because #1 depends on it and the decommission inventory (docs/APP-USER-DECOMMISSION-INVENTORY.md) marks it a runtime blocker. |
| 3 | `admin.fn_caller_organization_id()` | md5 `128e5f92d3cb0593ec2a6531cd6668a7` (LF) | `20260930280000`: md5 `128e5f92d3cb0593ec2a6531cd6668a7` | **No drift** (an earlier report of a repo md5 `0c0fd1a8…` was wrong). |
| 4 | `admin.fn_session_must_change_password()` | md5 `3da89e75…` (LF) | `20260930280000`: `3da89e7501eedd7a56db43c0788de4f1` | No drift. |
| 5 | `admin.fn_session_account_usable()` | md5 `e47eefa6…` (LF) | `20261007130000`: `e47eefa61c78c36d69be1be18cf21681` | No drift. |
| 6 | `admin.fn_auth_account_usable(uuid)` | md5 `829bc901…` (LF) | `20261007120000`: `829bc9018eb95b26c5cef8d24342a0d4` | No drift. |
| 7 | `mfin.fn_mfin_import_bank_statement` | md5 `6a55502f…` | no file defines it | **Open: production-only** (A2; found 2026-10-24). |
| 8 | Bodies last defined by the 2026-09-30 MFIN batch — `20260930231000` (post_document, post_pending_for_organization), `20260930232000` (run_report), `20260930233000` (voids, credit notes, period_for_date, batch_for), `20260930236000` (go-live: import_run_core, opening_balance_status, next_journal_number) | stored with **CRLF** line endings | LF | Line endings only (same text, confirmed by md5). Later migrations (e.g. `20261007210000`, `20261013190000`) are LF. md5 pins must use the live line endings. |
| 9 | `admin.app_user` | absent (renamed `admin.app_user_quarantine_20261007` by `20261007230000`) | `20261007230000` quarantines; the drop is pending | As designed. **Open:** the quarantine table's drop (docs/APP-USER-DECOMMISSION-PLAN.md). |
| 10 | `admin.user_organization` id counter | `user_organization_id` is **uuid DEFAULT gen_random_uuid()**, not a counter; the owner's counter check (2026-10-24) found no issue | — | **Closed: not an issue — uuid key.** The C14b-5 TEST's `user_organization_pkey` duplicate came from the test harness modelling the key as a serial; the clone now regenerates every primary key. |
| 11 | The ten functions C14b-7 rebuilds (close_period, create_ar/ap_credit_note, create_ar/ap_invoice_core, post_document, post_pending_for_organization, run_report, void_ar/ap_invoice) | md5s from the owner, 2026-10-25 (before C14b-7) | latest repo bodies | **No drift** before C14b-7: all ten matched the repo exactly (LF or CRLF as in #8). C14b-7a/b/c have since rebuilt seven of them; their pinned "after" md5s are in those files. |
| 12 | `mfin.fn_mfin_next_journal_number(bigint,text,date)` | md5 `b60500eed5621f26a54e81a69b918e4b` (**CRLF**; owner, 2026-10-25) | `20260930236000`: same md5 with production's CRLF | **No drift.** The test harness loads this body (with CRLF) and asserts the md5. |
| 13 | `mfin.fn_mfin_write_journal(bigint,uuid,date,text,text,text,text,jsonb,uuid,boolean)`, `mfin.fn_mfin_period_for_date(uuid,date)`, `mfin.fn_mfin_batch_for(bigint,uuid,date,text,uuid)` | write_journal `bb1285f2ba8c210b566b13e2afc7addd` (LF); period_for_date `1c4ce54743d74fda706115b4923ef31b` (**CRLF**); batch_for `4478b138e8859acb2c241aa82b6c6e49` (**CRLF**) (owner, 2026-10-25) | `20261013190000` (write_journal), `20260930233000` (the two helpers): same md5s with production's line endings | **No drift.** The test harness loads these bodies with production's line endings and asserts the md5s. |
| 14–17 | `fn_mfin_build_ar_invoice_render_model` (`5c854b8a…`), `fn_mfin_rip_generate` (`8b65abd0…`), `fn_mfin_update_recurring_invoice_proposal` (`5ab2f99d…`), `fn_mfin_post_recurring_invoice_proposal` (`2989f2e0…`), all LF | created by five migrations applied 2026-10-25, `20261025052021`–`20261025055225` | **not in this repository** (any branch) | **Production-only; reviewed (owner, 2026-10-25), no conflict with C14b-7a** — none chooses a GL date or period from `invoice_date`; the post creates through `fn_mfin_create_ar_invoice` outside import context, so `posting_date = invoice_date`. Still open: bring the five migrations into the repository (A3–A6). |
| 18 | `supabase_migrations.schema_migrations` | **recorded (owner's reviewer, 2026-10-25):** all 24 hand-applied files as `20261025170100` … `20261025172400`, now the latest version | files moved byte for byte into `supabase/migrations/` and `supabase/rollbacks/` (md5s checked against the originals and `migration-record/README.md`) | **Closed.** |
| 19 | Constraints, unique indexes and triggers vs the test harness | the harness modelled none of production's uniqueness rules on invoices, customers, vendors, projects, payments or receipts; C16-1's TEST stopped in production on `ap_invoice_entity_vendor_number_uq` (2026-10-25) | `mfin_harness_schema_check_QUERY.sql` now compares unique constraints, unique indexes, check constraints and triggers in BOTH directions on every harness table; the harness carries 108 objects replayed from the migrations | **Check run in production (owner, 2026-10-25: 104 rows). Harness now matches it** for every row the owner described (`prod_match.sql` in the harness, applied after the replay): (a) **names** — payment / receipt number uniqueness is `*_entity_number_norm_uq` only, organization_application's is `uq_organization_application_organization_application` only, user_context's is its primary key on `auth_user_id`; the harness's extra copies are gone. (b) **production's real gaps**, 0 violating rows there — no `(role_id, interface_id, privilege_id)` unique, no `(…_invoice_id, line_number)` uniques, no `account_posting_semantics_chk` — removed from the harness; **C16-4** proposes adding them. (c) **production-only objects** added: the P2-04 posted-journal immutability triggers, and `import_job_entity_code_check` allowing `bank-account` / `bank-statement` (its value order is a guess: if the re-run shows OBJECT DIFFERS on it, paste that row). (d) the five triggers production lacks: #20. All 13 suites re-run green (364/364); **no TEST or PROPOSED file passed only because of a gap** (details: commit message of this change). Harness: 209 objects (was 221). Still open: the remaining rows of the 104 that were not described; `20261015110000` / `20261015120000` objects; `trg_mfin_provision_on_grant`. |
| 21 | `admin.role_interface_privilege`: active ALLOW grants today's validator refuses | **checked in production (owner's reviewer, 2026-10-25, read-only):** ADMIN 164 MFIN (41 interfaces) + 203 other-application (53 interfaces), unused; PLATFORM_ADMINISTRATOR the same 164 + 203, **used by 1 active user in org 2**; HRADMIN 1 and WFO_ADMIN 1 non-MFIN, unused | the validator (`fn_validate_role_interface_privilege` 81142fa1…, `fn_is_valid_role_interface` 0163c24e…, both LF) is in no repository file | **(a) DONE: C16-5 applied 2026-10-25, TEST passed** — 369 off and recorded (ADMIN 367, HRADMIN 1, WFO_ADMIN 1), 180 own-application grants kept, validator enabled. **(b) open, deferred until after go-live** (PLATFORM_ADMINISTRATOR's 367). |
| 20 | Five triggers the harness had and production does not (`OBJECT MISSING IN PRODUCTION`) | absent | see each | Classified below; `mfin_c16_drift_triggers_QUERY.sql` (read-only) confirms each in production. All five removed from the harness. |
| 22 | 16 migrations applied in production on 2026-10-25 by teammates | **applied in production, not in MFIN-uday** (owner's reviewer): `20261025052021 mfin_invoice_template_and_render_snapshot`, `20261025052237 mfin_ar_invoice_render_model`, `20261025054456 mfin_recurring_invoice_tables`, `20261025055031 mfin_recurring_invoice_internals`, `20261025055225 mfin_recurring_invoice_rpcs` (these five: A3–A6), `20261025073412 mfin_recurring_invoice_nav_entry`, `20261025073515 mfin_legal_entity_email_sender`, `20261025073625 mfin_email_routing_no_customer_fix`, `20261025083616 mfin_mcp_001_schema`, `20261025083713 mfin_mcp_002_auth`, `20261025083859 mfin_mcp_003_read_tools`, `20261025084413 mfin_mcp_004_propose_tools`, `20261025151236 mfin_mcp_005_admin_rpcs`, `20261025152055 mfin_mcp_006_privilege_paths`, `20261025161142 mfin_mcp_007_pin_search_path`, `20261025163039 mfin_mcp_008_security_review_fixes` (the last two reported by the record's WARNING when it ran) | **in no branch of origin.** `git fetch origin` (no merge), 2026-10-25: none of the 26 branches holds any of these files or any text naming `mfin_mcp` / `fn_mfin_mcp_` (newest branches: MFIN-uday, druthionOne-Homepage-Rebuild, MFIN-Reconciliation, DrutionOne_AI), nor does any local checkout. They were applied straight to the database (SQL Editor / Lovable / another repository). | **Open:** ask the teammates for the source, and commit it as migrations so production's history is reproducible. Our pinned functions are unchanged by them (reviewer), C16-5's 369 grants are still off, `fn_mfin_import_run` is still revoked. The migrations record is renumbered above them (#18). |
| 23 | MCP functions (from #22) | ~35 `mfin_mcp.*` functions, none executable by anon or authenticated; six `mfin.fn_mfin_mcp_*` executable by **authenticated**, all SECURITY DEFINER: `create_key`, `decide_request`, `list_keys`, `list_requests`, `my_roles`, `revoke_key` | bodies not in any branch | **Reviewed (owner's reviewer, in production, 2026-10-25, ~19:31 UTC — after `mfin_mcp_007` / `008`): passes.** Reviewed md5s below. Remaining note: the source is in no branch (#22). |
| 24 | `wfo.fn_save_my_timesheet(date,jsonb,text)` | md5 `3e97687ca31da5c508bad8589431e79e` | `migrations/20261014232919_wfo_fn_save_my_timesheet_v2.sql`: same md5, exact match | **Closed.** Owner decision 2026-10-30: production kept; recorded by `20261030100000_record_live_save_my_timesheet_and_folder_create.sql`. The later `migrations/20261015110000_wfo_project_rebaseline_and_repoint.sql` redefines this function (adds billable-hours handling); that version is **not live** and is not applied by the recording migration. Relates to #19's still-open item on `20261015110000` / `20261015120000` objects — this is one of them. |
| 25 | `mfin.fn_mfin_document_folder_create(jsonb)` | md5 `e5faa53fef7d77e3e917178d99186553` | closest repo version `f60e0da664db603a0962bbd5219a6ebb` (`mfin_c10b_01_download_grants_and_vault_folders_PROPOSED.sql`, promoted byte-identical into `migrations/20261025170300_mfin_c10b_download_grants_and_vault_folders.sql`) | **Closed.** Owner decision 2026-10-30: production kept; recorded by `20261030100000_record_live_save_my_timesheet_and_folder_create.sql`. No repository file made this change until now; it was patched directly in production outside any migration, differing from the repo in exactly one place: repo reads `if v_fy is not null and mfin.fn_mfin_org_of_fiscal_year(v_fy) is distinct from v_org then`; live reads `if v_fy is not null and not exists (select 1 from mfin.fiscal_year fy join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id where fy.id = v_fy and fc.organization_id = v_org) then`. Believed functionally equivalent. Whether `mfin.fn_mfin_org_of_fiscal_year` still exists in production remains unknown. |
| 26 | `storage.objects` policy `authenticated can manage druthion branding assets` | **covers only** `application-logos`, `application-watermarks`, `country-flags` (owner's read, bug report 2026-10-30) | `20260906160000_add_org_module_interface_media.sql` widens the SAME policy name to also cover `organization-logos`, `application-module-icons`, `application-interface-icons` | **Closed.** Owner applied `admin_02_media_bucket_policies_PROPOSED.sql` (the Fix C revision) in the Supabase SQL Editor on 2026-10-30: "Success. No rows returned." Verification showed all 3 new policies present with the expected command scope — `"organization logos are publicly viewable"` (SELECT), `"org editor manages own organization logo"` (ALL), `"confirmed administrator manages module and interface icons"` (ALL) — matching the file's own postcheck exactly. See `docs/mfin-playbook/reports/evidence/2026-10-30/admin_02_deployment_2026-10-30.md`. The widening in `20260906160000` itself remains unapplied and untouched (this fix added new, separately named policies instead, never re-widening the original branding policy, per the owner's explicit instruction). Not independently re-verified by this session (no production access) — recorded from the owner's own report. |
| 27 | `admin.notification`, its three client RPCs, and `mfin` trigger `trg_bank_recon_notify` | **did not exist** before 2026-10-30 | `admin_03_notifications_PROPOSED.sql`: the notification inbox, `admin.fn_notify` (internal), `fn_my_notifications` / `fn_my_notification_unread_count` / `fn_mark_notifications_read` (client RPCs), and `mfin.fn_mfin_notify_bank_reconciliation_event()` + trigger `trg_bank_recon_notify` (AFTER UPDATE OF status ON `mfin.bank_reconciliation`) | **Closed.** Owner applied `admin_03_notifications_PROPOSED.sql` in the Supabase SQL Editor on 2026-10-30: "Success. No rows returned." Verification: `table_ok=true`, `trigger_count=1`, `rpc_ok=true`, `notify_exposed=false` — all four matching the file's own PART 6 postcheck exactly (table + RLS + guard present, exactly one non-internal trigger on `mfin.bank_reconciliation`, `authenticated` can execute the three client RPCs, `authenticated` cannot execute `admin.fn_notify` directly). No existing `mfin.fn_mfin_bank_recon_*` function was touched. See `docs/mfin-playbook/reports/evidence/2026-10-30/admin_03_deployment_2026-10-30.md`. Not independently re-verified by this session (no production access) — recorded from the owner's own report. |
| 28 | `mfin.accounting_book.book_type` | **free text pre-fix:** `PRIMARY` x4, `'DTS LLC'` x1 (book `a49f55ff...`), `'LEDGER'` x1 (book `00ba918a...`) — Playbook gap G6, owner-confirmed 2026-10-22 | `mfin_p2_06_book_type_normalization_PROPOSED.sql`: normalizes the two org-178 rows to `book_type := book_code`, then adds `chk_mfin_accounting_book_type` (`book_type in ('PRIMARY', 'SECONDARY')`) and a partial unique index (at most one active PRIMARY book per `legal_entity_id`) | **Closed.** Owner confirmed 2026-10-31: `chk_mfin_accounting_book_type` exists live and enforces `book_type in ('PRIMARY', 'SECONDARY')` — the normalization and the guard are both in production. See `docs/mfin-playbook/reports/evidence/2026-10-31/mfin_p2_06_confirmed_applied_2026-10-31.md`. Not independently re-verified by this session (no production access) — recorded from the owner's own confirmation. Frontend (book-type select, shared display-label map) updated to match in the same change that records this row. |

**2026-10-30 — production-state check summary.** Ran `PROD_STATE_CHECK_QUERY.sql` against production: of the 17 live functions whose md5 matched no `*_PROPOSED.sql` version, 7 are explained by in-place-rewrite migrations that `replace()` on `pg_get_functiondef` and assert a pinned "after" md5 (`20261025172000_mfin_c16_2_org_today`, `20261025171700_mfin_c14b7c_import_true_dates`, `20261007165000_cascade_ats_block` — production matches all 7 exactly), 4 are simply older live versions of a proposed file that is not yet deployed (`fn_assign_lifecycle_task`, `fn_start_employee_journey`, `fn_submit_my_timesheet`, `admin.fn_app_raise`; expected — see each one's PROPOSED file), and 2 are real drift, now rows #24 and #25 above.

**#20 — the five triggers, classified** (evidence: the repository, and `docs/new-database-onboarding/`, generated 2026-09-24 from an exact structure-only dump of the then-live schema):

| Trigger | Created by | Class | Evidence |
|---|---|---|---|
| `admin.organization` `trg_organization_prevent_cycle` | `20260915120000` | **Replaced** (applied, later dropped outside the repository) | In the 2026-09-24 live dump. M-F `20260927200700` adds `trg_protect_organization_hierarchy`, which rejects self-parent, 2-node and n-node cycles and concurrent opposite moves; inserts are covered by `trg_enforce_organization_root_invariant` (`20260927201500`). No repository file drops the old trigger. |
| `admin.application_interface` `trg_auto_provision_admin_for_interface` | `20260909020000` | **Replaced** (applied, later dropped outside the repository) | In the 2026-09-24 live dump. Its body inserts with `ON CONFLICT (role_id, interface_id, privilege_id)`, which needs the unique production does not have: with it present, every interface registration since (e.g. `20261019090000` bank interfaces, the C-files) would have failed. Grants are now explicit and ledgered per file, plus global-role sync (`20261009140000`). Do NOT restore it with C16-4: it would auto-grant FULL_ACCESS on every new interface. |
| `admin.user_role` `trg_block_obsolete_mfinadmin_assignment` | `20261007102000` | **Never applied as written** (most likely) | Not in the 2026-09-24 dump (it predates the file). The file is a one-off cleanup of six temporary identities plus a guard on the obsolete `MFINADMIN` role; the guard is moot once `MFINADMIN` is gone. The query shows whether `MFINADMIN` rows remain and whether the function exists (function present ⇒ applied and the trigger dropped). |
| `mfin.ar_invoice` `trg_ar_total` | — | **Harness-only** | A stand-in in the harness mocks (`mock14b_addendum.sql`, `fn_mfin_fill_total`) filling `total_txn_amount` for the create stand-ins; no repository file has ever created it. Production's create cores set the total themselves. |
| `mfin.ap_invoice` `trg_ap_total` | — | **Harness-only** | As above. |

**#21 — grandfathered cross-application grants (security review).**

*The rule (production, read 2026-10-25).* `trg_validate_role_interface_privilege` → `admin.fn_validate_role_interface_privilege()`
(md5 `81142fa13101fc8891b18f01f65cb677`, LF):
- on INSERT / UPDATE of a grant with `status = true` and `effect = 'ALLOW'`, requires
  `admin.fn_is_valid_role_interface(role_id, interface_id)` (md5 `0163c24e6e723c01da283cdd49c9bef3`, LF);
- blocks moving a grant to another role unless `admin.fn_is_confirmed_administrator()`.

`fn_is_valid_role_interface` requires:
- the role is active;
- the interface, its module and its application are active;
- **the interface belongs to the role's OWN application** (`ai.application_id = r.application_id`, the 20260930353000 fix);
- a global role (`organization_id` null) needs nothing more; an org-owned role also needs an active
  `organization_application` and an active `role_application`.

The rule guards writes only: the read path joins active grants on `(role_id, interface_id)` without re-checking, so a
grandfathered grant still works for anyone holding the role on that interface.

*What fails it today (status true, ALLOW):*

| Role | Grants | Interfaces | Used by |
|---|---|---|---|
| ADMIN (role 1) | 164 MFIN + 203 other applications | 41 MFIN + 53 other | nobody (0 active user_role rows) — dormant |
| PLATFORM_ADMINISTRATOR | the same 164 + 203 | the same | **1 active user, org 2** |
| HRADMIN | 1 (not MFIN) | 1 | nobody — dormant |
| WFO_ADMIN | 1 (not MFIN) | 1 | nobody — dormant |

*Likely origin:* `trg_auto_provision_admin_for_interface` (#20) gave FULL_ACCESS on every new interface while it was
live, before the own-application rule (20260930353000) existed. ADMIN's and PLATFORM_ADMINISTRATOR's identical sets fit
that, and the HRADMIN / WFO_ADMIN singles look like one-off cross-application grants from the same period.

Read-only query (now asks production's own `fn_is_valid_role_interface`): `mfin_c16_admin_grandfathered_grants_QUERY.sql`.

*Applied (2026-10-25, owner's reviewer):* C16-5 is live; its TEST passed: 369 grants off and in
`mfin.grant_status_ledger` (ADMIN 367, HRADMIN 1, WFO_ADMIN 1); the three roles keep their 180 own-application grants;
PLATFORM_ADMINISTRATOR untouched (367, deferred); `trg_validate_role_interface_privilege` still enabled.

*Decision (owner, 2026-10-25):* **(a) approved as C16-5**, with an explicit exception to the WFO no-grant-change rule
for exactly these rows. File: `mfin_c16_5_01_dormant_cross_app_grants_off_PROPOSED.sql` (+ rollback, VERIFY, TEST).
- Ledger: `mfin.grant_status_ledger`, one row per grant: id, role / interface / privilege with codes, prior status and
  effect, when and who.
- The preflight pins both validator md5s, takes the exact counts 367 / 1 / 1, and requires no active user_role on them.
- The rollback disables `trg_validate_role_interface_privilege` around its one UPDATE only, under an ACCESS EXCLUSIVE
  lock, then drops the ledger.

**(b) deferred until after go-live.** The PLATFORM_ADMINISTRATOR user is **admin@druthion.com in org 2 "Druthion
Platform Operations"**, active today. Org 2 is entitled to DRUTHI, MFIN, ROOT and WFO, so the legitimate route below is
open: an MFIN role assigned in org 2. Until then that user's MFIN (and other-application) reach rests on the 367
grandfathered grants, which C16-5 leaves on.

*The options as proposed:* Either is a change to `admin.role_interface_privilege` rows. The WFO rules
("Never change roles, grants or `admin.role_interface_privilege` rows") apply, so **each needs the owner's explicit
exception** first.

- **(a) Switch off the dormant ones: ADMIN's 367, HRADMIN's 1, WFO_ADMIN's 1.**
  - A recorded, reversible PROPOSED file: `status = false`, no delete. Each row's id and prior state go into a ledger
    (`mfin.migration_grant_ledger` or a C16 ledger), so the rollback restores exactly those rows.
  - Preflight:
    - refuses unless the counts are exactly 367 / 1 / 1 and each row fails `fn_is_valid_role_interface`;
    - refuses if any active `user_role` row uses one of them (they must still be dormant at apply time).
  - Safe to apply: the validator only checks active ALLOW grants, so setting `status = false` passes it, and
    inactive grants give no access.
  - ⚠️ The rollback is not a plain UPDATE. Setting `status` back to true is an ACTIVE ALLOW write, which the validator
    refuses for exactly these rows. The rollback must disable `trg_validate_role_interface_privilege` for its own
    statement and re-enable it in the same transaction (postgres, SQL Editor). The file would state that.
- **(b) PLATFORM_ADMINISTRATOR: reach MFIN the legitimate way, then retire its cross-application grants.**
  - Today the one user in org 2 reaches MFIN, and the other applications, only through grants the rule forbids.
  - The legitimate path is the one every MFIN user has: an MFIN role (global MFIN_ADMIN, application MFIN), assigned in
    an MFIN-entitled organization through the normal assignment functions, which run both validators. That gives
    MFIN_ADMIN's ledgered grants, nothing wider. The same applies to the other 53 interfaces: each application's own
    admin role.
  - Order:
    1. Confirm what the user does with MFIN in org 2, whether org 2 is MFIN-entitled (`organization_application`), and
       whether platform-wide reach is intended (`fn_mfin_privileged_orgs` treats some platform roles as privileged
       across organizations, 20260930237000).
    2. Assign the MFIN role(s) by the normal path.
    3. Only then switch PLATFORM_ADMINISTRATOR's 367 grants off, as in (a), with a preflight that refuses while any user
       relies on them without the replacement role.
  - Done in the other order, that user loses MFIN access.

**#23 — the six client-callable MCP functions (security review). Reviewed 2026-10-25 by the owner's reviewer, in
production** (read-only; `mfin_c16_mcp_review_QUERY.sql`):
- All six authenticated-callable `mfin.fn_mfin_mcp_*` (`create_key`, `decide_request`, `list_keys`, `list_requests`,
  `my_roles`, `revoke_key`) check `admin.fn_session_account_usable()` and the caller's organization, and scope every
  query to it.
- `create_key` checks `_holds_role` and stores sha256 hashes only.
- `revoke_key` and `list_keys`: the key's owner, or an organization admin (ORG_ADMIN / MFIN_ADMIN).
- `decide_request`:
  - enforces requester ≠ approver;
  - requires APPROVE on `MFIN_ACC_BATCH`;
  - re-checks the requester's role and the key's revocation;
  - creates through the normal create RPCs (so their own guards, triggers and C16-1 apply).
- Schema `mfin_mcp` and its ~35 functions and tables are closed to anon and authenticated.

Open notes (not defects; for the owner):
- [x] **One APPROVE right covers every request kind.** APPROVE on `MFIN_ACC_BATCH` lets its holder approve any MCP
  request type (invoice, bill, journal, …). **Owner's decision (2026-10-25): keep one APPROVE right for all MCP
  request kinds for now; revisit after go-live.**
- [x] **Which bodies were reviewed?** Resolved: the reviewer read them at ~19:31 UTC, after `mfin_mcp_007` (16:11 UTC)
  and `mfin_mcp_008` (16:30 UTC), so the review covers the current versions. **Reviewed versions (production md5s):**

  | Function | md5 |
  |---|---|
  | `mfin.fn_mfin_mcp_create_key` | `0be3b31e3d2c5c02925e9c82e4e8b6ba` |
  | `mfin.fn_mfin_mcp_decide_request` | `901a428367f7b23f11ff791001c0effb` |
  | `mfin.fn_mfin_mcp_list_keys` | `f9bf23565d1b601487f57699029e00cf` |
  | `mfin.fn_mfin_mcp_list_requests` | `f18e552137daff233d7e677fcde89122` |
  | `mfin.fn_mfin_mcp_my_roles` | `39a3990e60e7698e148bd54332b02989` |
  | `mfin.fn_mfin_mcp_revoke_key` | `573dfd66afc26c45f2a2f0fca22f4ea2` |
  | `mfin.fn_mfin_mcp_is_org_admin` (the owner-or-org-admin check `revoke_key` / `list_keys` use) | `7a47d2d47f19f328fd9d6f65b0767478` |

  A different md5 later means the function changed after review: re-run query 1 of `mfin_c16_mcp_review_QUERY.sql`.
- [ ] **The MCP source is in no repository branch** (#22). Until it is committed, these reviewed bodies cannot be
  diffed or re-pinned. Record their md5s from query 1 when the source arrives.

- [ ] **B1** Close #1, #2, #7 and #14–17: the A items above.
- [ ] **B2** Close #9: drop the quarantined `admin.app_user`, following the decommission plan.
- [x] **B3** Close #18: the migrations record — done 2026-10-25.
- [ ] **B4** Re-run `mfin_harness_schema_check_QUERY.sql` in production after each schema change: 764 columns in 67 tables
  and views and 214 constraints / unique indexes / triggers, both directions; 0 rows means production matches what the
  tests run on (#19).

## C. Concurrency

- [ ] **C1 The C10b race guard** (vault folders).
  - The soft delete takes `FOR UPDATE` on the folder. `fn_mfin_guard_document_folder_active` (the trigger on filing into
    or creating under a folder) reads it `FOR SHARE`. The two conflict, so nothing can be filed into a folder while it is
    being deleted (C10b D10, `mfin_c10b_01_…_PROPOSED.sql:82, 283, 459`).
  - Review: does every path that files a document or creates a sub-folder go through that trigger, including any
    production-only function? Is the count-then-delete done after the lock (line 459 says "FOR UPDATE first, then count")?
  - Not exercised concurrently in the harness, because PGlite is a single connection.
- [ ] **C2 Concurrent import commits.** One per-organization advisory lock serializes the staged and old import paths:
  `pg_advisory_xact_lock(hashtextextended('mfin.import:' || org, 0))`. It is taken by:
  - stage and commit (C14 D10, C14b-3);
  - the old `fn_mfin_import_run` (substitution in C14).

  After the lock, commit locks its job `FOR UPDATE` and re-reads its status, so the same job cannot be committed twice.

  Migration-run actions take a second lock, `'mfin.migration_run:' || org` (start, complete, reopen), plus
  `migration_run … FOR UPDATE` in `fn_mfin_migration_run_for(..., true)`.

  Review:
  - Lock order: is any path taking the run lock and then the import lock, while another takes them in the opposite order
    (deadlock)? From the source, commit takes import → run row, and complete/reopen take run → run row, with no import
    lock. To confirm, including C14b-7c's stage/commit wrappers.
  - Does sign-off (C14b-5) see a commit that is in flight? Complete holds the run advisory lock but not the import lock,
    so a commit into the same run could interleave between Compare and sign-off. Check whether the
    `fn_mfin_guard_migration_lock` trigger closes that, and test it with two sessions on a scratch database.
  - Do production-only paths (A2 bank-statement import) take the import lock?
  - **2026-10-25, from the source:** the two paths share no lock. Commit takes the IMPORT advisory lock and reads the run
    without a row lock (`fn_mfin_import_center_job_params`). Sign-off takes the MIGRATION-RUN advisory lock and the run
    row `FOR UPDATE`. `fn_mfin_guard_migration_lock` reads committed state only, so it cannot see a sign-off in flight.
    Likely result in both orders: a COMPLETED run holds an opening import its signed Compare did not include.
  - **Script to confirm:** `supabase/ats-adoption/race/mfin_c16_race_signoff_vs_commit.sh`.
    - Run it against a Supabase BRANCH database; it refuses the production project.
    - It runs both orders with real overlap and prints SAFE / RACE per order.
    - Not yet run: psql is not available in this session.
    - If RACE is confirmed, the fix is a commit into a run taking the run row `FOR SHARE` (or the migration-run lock)
      before the lock trigger.
  - **Fix proposed (C16-3): `mfin_c16_3_01_migration_run_commit_lock_PROPOSED.sql`.** `fn_mfin_guard_migration_lock`
    (the trigger every opening write meets: Import Center commit, old `fn_mfin_import_run`, opening-balance posting, the
    opening reversal) takes the migration-run advisory lock before reading the run's status. Lock order stays
    import → migration-run; nothing takes them the other way round. Harness: the lock is held for an opening write and
    not taken for an ordinary one (single session). **The two-session proof is still the race script on a branch:
    after C16-3 both orders must print SAFE.**
- [ ] **C3** `fn_mfin_post_pending_for_organization` posts in a loop without an organization lock. Check whether two
  concurrent calls could post one document twice (post_document should refuse the second, since the document is already
  linked to its journal).

## D. Dates

- [ ] **D1 (C16-2) The UTC "today" default.** Fix proposed: `mfin_c16_2_01_org_today_PROPOSED.sql` (cut-over checks and report defaults; the void / credit / reversal / journal / opening-balance defaults remain on `current_date`).
  - Server-side `current_date` follows the session time zone, which is UTC on Supabase. It is the default for:
    - the void date (5 functions);
    - the credit date (2);
    - the report as-of date (`fn_mfin_run_report`, `fn_mfin_report_export`);
    - the reversal and journal date;
    - "the cut-over date cannot be in the future" (C14b-3 :218, C14b-4 :335, :372, :410).
  - For a user east of UTC early in the morning, "today" is still yesterday, so their real today is refused as "in the
    future". For a user west of UTC in the evening, a default void or report date is tomorrow.
  - `admin.organization.time_zone` exists but is read only by the year-end rollover (`20261013190000:303`).
  - The frontend's local-date helper (VENDOR `lib/today.ts`) is correct. The mismatch is only where the server fills a
    default or compares with `current_date`.
  - Decide: pass the client's local date explicitly everywhere, or compute "today" in the organization's time zone in
    one helper.
- [ ] **D2 (C16-1) The period is not checked against the document's date.** Fix proposed: `mfin_c16_1_01_document_period_covers_PROPOSED.sql` (a trigger, so every create path is covered). The create cores accept any `accountingPeriodId`
  that has a fiscal year, and post_document posts in that period, so a direct caller could post a document into a period
  its date is not in. The import paths pass the right period. (Found in the C14b-7d review.)
- [ ] **D3** C14b-7 open item: posting dates of documents created before C14b-7a equal their invoice date. Old opening
  items keep their clamped dates; the true date survives only in the line text (C14b-7a D2).

## E. Open go-live items

- [ ] **E0 C16-4** (`mfin_c16_4_01_missing_integrity_rules_PROPOSED.sql`): the grant unique, the AR/AP line-number
  uniques and `account_posting_semantics_chk` (#19 b). Its preflight locks the four tables and refuses, naming the
  counts, if any row would violate a rule; VERIFY query 2 lists such rows. Once applied, the role screen's "add grant"
  shows a duplicate as an error instead of saving a second copy.
- [x] **C14 complete (2026-10-25):** every piece applied with its TEST passed, the old import retired, every file recorded as a migration. Closeout: `docs/mfin-playbook/reports/C14_2026-10-25_closeout.md`.
- [x] **E1 C14b-6** (retire the old import functions): applied 2026-10-25 after the owner tested the new Import Center; TEST passed.
  `fn_mfin_import_run` and `fn_mfin_post_opening_balances` are now server-only; imports go through the staged path.
- [x] **E2** The migrations record (#18 / B3): recorded in production 2026-10-25 (`20261025170100` … `20261025172400`, all 24); the staged copies are in `supabase/migrations/` and `supabase/rollbacks/`.
- [x] **E3** C14b-7d: closed 2026-10-25 — none of the 17 functions must change (owner reviewed A3–A6); no C14b-7d file.
- [ ] **E4** Accessibility and mobile (C15):
  - Discovery is in `docs/mfin-playbook/reports/C15_discovery_2026-10-25.md`.
  - The HIGH items (dialog focus, keyboard opening of invoices, the phone navigation rail, phone line editors, faint and
    on-accent contrast) should be fixed before go-live for keyboard and phone users.
- [ ] **E5** Correctness issues found in C15 discovery:
  - `ImportScreen.tsx:192` turns a failed read into an empty list.
  - `BankAccountScreen.tsx:81` swallows a refused reactivation.
- [ ] **E6** P3 `MFIN_ADM_SETUP` (Getting Started): it is not known whether its proposed file is applied. Confirm with the
  owner or by query.
- [x] **E8 go-live 01 — LIVE** (applied 2026-10-26 by the owner's reviewer; `mfin_golive_01_admin_screens_PROPOSED.sql`,
  md5 `8065ee7ee2b7b3fad7f111eb24fd641b`). TEST passed:
  - 50 rows added and valid (ledger `mfin.user_role_assignment_ledger`, change code `GOLIVE-01`);
  - no MFIN_ADMIN holder in 178 / 179 / 180 / 181 / 220 misses any of the eight screens (BANK_RECON, BANK_STATEMENT,
    TRANSFER, ADM_BANK_ACCOUNT, ADM_SETUP, MI_STATEMENT, MO_STATEMENT, MI_RECURRING_INVOICE);
  - nothing in 221 / 224;
  - READ confirmed as the user on 30 assignments.

  Not exercised, password change pending: udayd@ in 179, manaswini@ in 181, msdprime@ in 220. Their rows are valid; their
  READ was not checked as them. They should sign in and change their password before go-live.
  Migrations record: `20261025172500 mfin_golive_01_admin_screens` recorded in production 2026-10-26 (the latest version);
  the file and its rollback are in `supabase/migrations/` and `supabase/rollbacks/`.
- [ ] **E7** L19: the imported trial balance must agree before go-live is complete. This is enforced by the C14b-5
  sign-off: differences require a note, and the run then locks the book's opening imports. Confirm each organization's
  migration run is completed, or deliberately left open, at go-live.

## F. Standing review checks (every function C16 touches)

- [ ] SECURITY DEFINER with a fixed `search_path`.
- [ ] Execute granted to `authenticated` only (revoked from PUBLIC and anon). No grant to `authenticated` on internal
  cores (`*_core`, `fn_mfin_write_journal`, `fn_mfin_post_opening_balances` after C14b-0).
- [ ] Every function rechecks `admin.fn_caller_organization_id()`, `admin.fn_session_must_change_password()` and
  `admin.fn_has_interface_privilege_in_org(...)`.
- [ ] Role and grant changes are ledgered in `mfin.migration_grant_ledger` (C10, C10b, C14, C14b-3, C14b-5).
- [ ] No component_key resolves to code outside the frozen registry (`mfin-component-registry.ts`; C14b-6f's key
  `mfin.administration.import_center` is in it).

Read-only check of the harness's tables and columns (names, data types, defaults, nullability, identity) against
production: `supabase/ats-adoption/mfin_harness_schema_check_QUERY.sql`.
