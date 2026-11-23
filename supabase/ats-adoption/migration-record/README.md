# Migration record — DONE (24 files, go-live 01) · PENDING: P11c + P12 (both now APPLIED, not yet RECORDED)

**Update, 2026-10-30:** both P11c and P12 are now **applied to production** (the owner, 2026-10-30
— P12's evidence: `docs/mfin-playbook/reports/evidence/2026-10-30/p0_deployment_verification
_2026-10-30.md`; P11c's: `docs/mfin-playbook/reports/evidence/2026-10-30/p11_ledger_reports_TEST
_result_2026-10-30.json`, `"p11c": "live"`). The "Pending" entry below described them as "staged,
NOT applied" as of 2026-10-27 — that half is now stale; **neither has been RECORDED** (the
`mfin_migration_record_p11c_p12_PROPOSED.sql` step below, which writes to `supabase_migrations
.schema_migrations`) — that part of the pending entry still holds exactly as written. This
session did not run the record step (no production access) — only noting that its precondition
("both live") is now met, so it is ready whenever the owner runs it.

**Pending (2026-10-27): P11c and P12 — staged, NOT applied, NOT recorded.**
- Staged copies (byte for byte; md5 as in the record file): `migrations/20261027100000_mfin_p11c_ageing_posted_and_unapplied.sql`,
  `migrations/20261027100100_mfin_p12_collections_posted_and_unapplied.sql`, and their `rollbacks/`.
- Order: apply both ats-adoption PROPOSED files → `mfin_migration_record_p11c_p12_VERIFY.sql` (both `live`) →
  `mfin_migration_record_p11c_p12_PROPOSED.sql` (refuses unless both are live) → VERIFY again (both `recorded`) → only
  then `git mv` the staged copies into `supabase/migrations/` and `supabase/rollbacks/`. Never `db push` them.
- Undo the record only: `mfin_migration_record_p11c_p12_PROPOSED_rollback.sql`.

**Also applied to production 2026-10-30, no migration-record scaffolding prepared yet (separate
from the P11c+P12 pair above):** `mfin_006_01_collections_expenses_book_scope_PROPOSED.sql` (after
P12) and `mfin_p06g2_01_recon_history_PROPOSED.sql`. See each file's own header and
`docs/mfin-playbook/reports/MFIN_P0_deployment_runbook_2026-10-30.md` for their applied status and
evidence. Building a `migration-record` pair for these two (staged copy + VERIFY + record
PROPOSED, matching the P11c+P12 pattern above) is separate, not-yet-requested work.


**Recorded in production 2026-10-25** (owner's reviewer): all 24 versions `20261025170100` … `20261025172400`. Its WARNING
named two teammate migrations applied after this record was built (`20261025161142`, `20261025163039`; C16_DRIFT #22).
The staged copies were then moved (git mv, byte for byte) into `supabase/migrations/` and `supabase/rollbacks/`; the
`migrations/` and `rollbacks/` folders named below no longer exist here. The md5 table below still describes those files.


The 24 ats-adoption files below were applied to production by hand in the Supabase SQL Editor. This folder records them as
migrations without running them again. Regenerated 2026-10-25 for every file applied so far, in the actual apply order;
it replaces the earlier records (e5e9dc0: 18 files; 864f5c9: 24 files after 20261025055225), neither of which was run.

**Order of operations**
1. Run `mfin_migration_record_VERIFY.sql` (read-only) in production. Expect `20261025152055` as the last version and none of
   the 24 below (queries 3–5).
2. Owner approval, then run `mfin_migration_record_PROPOSED.sql` (one transaction). It inserts 24 rows (version, name) into
   `supabase_migrations.schema_migrations`. It refuses — and writes nothing — if a piece's own objects are not live, if
   any of its 24 versions or names is already recorded, or if anything is recorded above `20261025170000`. Versions newer than
   `20261025152055` (but below `20261025170000`) only raise a WARNING.
   Rollback: `mfin_migration_record_PROPOSED_rollback.sql` (deletes exactly those 24 rows).
3. Run the VERIFY again: all 24 `recorded`.
4. Only then: `git mv migrations/* ../../migrations/` and `git mv rollbacks/* ../../rollbacks/`. Until step 3 is confirmed
   the copies stay here, so `supabase db push` can never pick them up.
5. Never `db push` these: every file's preflight refuses on objects that already exist.

Each copy is byte for byte the `ats-adoption/` original (md5 below; rollbacks likewise). The originals stay where they are.
Versions start at `20261025170100`, above `20261025170000`. Production holds 14 migrations applied on 2026-10-25 by teammates — the
newest `20261025152055` — none of them in MFIN-uday or any other branch of origin (C16_DRIFT #22).

| # | Piece | Staged copy (in `migrations/`) | Original | md5 |
|---|---|---|---|---|
| 1 | C10 | `20261025170100_mfin_c10_document_vault.sql` | `mfin_c10_01_document_vault_PROPOSED.sql` | `fdeb33fa7b7288f68a4fb471ee99c51c` |
| 2 | C2b | `20261025170200_mfin_c2b_role_application_mfin.sql` | `mfin_c2b_01_role_application_mfin_APPLIED.sql` | `933d1e1751b5c8b9b02cb0367a8477d3` |
| 3 | C10b | `20261025170300_mfin_c10b_download_grants_and_vault_folders.sql` | `mfin_c10b_01_download_grants_and_vault_folders_PROPOSED.sql` | `076ae83e6f9000f8508d31a48da2588c` |
| 4 | C13 | `20261025170400_mfin_c13_reports.sql` | `mfin_c13_01_reports_PROPOSED.sql` | `252c76fc3df984f2d9dbbb4fe673e4a6` |
| 5 | C13b | `20261025170500_mfin_c13b_export_header_period.sql` | `mfin_c13b_01_export_header_period_PROPOSED.sql` | `6eb9115cc40502577c007406908976f0` |
| 6 | C14 | `20261025170600_mfin_c14_import_center_staged.sql` | `mfin_c14_01_import_center_staged_PROPOSED.sql` | `12645525b0ba4448aa9174b30a67ade0` |
| 7 | C14c | `20261025170700_mfin_c14c_old_import_open_ar_duplicates.sql` | `mfin_c14c_01_old_import_open_ar_duplicates_PROPOSED.sql` | `4f60d4e0f3c3a6bc44f929b8e42abf55` |
| 8 | C14b-1 | `20261025170800_mfin_c14b1_import_presets_and_mappings.sql` | `mfin_c14b1_01_import_presets_and_mappings_PROPOSED.sql` | `7058f7edf2d88ffa2b0fcdf381d5213f` |
| 9 | C14b-0 | `20261025170900_mfin_c14b0_revoke_post_opening_balances.sql` | `mfin_c14b0_01_revoke_post_opening_balances_PROPOSED.sql` | `4b0d49732c7f52334827133ef5957d95` |
| 10 | C14b-2 | `20261025171000_mfin_c14b2_account_crosswalk.sql` | `mfin_c14b2_01_account_crosswalk_PROPOSED.sql` | `81e2c2e069611ec49b73662dde7417e1` |
| 11 | C14b-3 | `20261025171100_mfin_c14b3_opening_tb_staged.sql` | `mfin_c14b3_01_opening_tb_staged_PROPOSED.sql` | `6ec45f77d9e618bb67e6f864e1b5d135` |
| 12 | C14b-4 | `20261025171200_mfin_c14b4_migration_wizard.sql` | `mfin_c14b4_01_migration_wizard_PROPOSED.sql` | `c0aafb67ccf3705833ec06166ea77a04` |
| 13 | C14b-5 | `20261025171300_mfin_c14b5_migration_signoff.sql` | `mfin_c14b5_01_migration_signoff_PROPOSED.sql` | `b9d3517c34e2cb961b0b41717f52359d` |
| 14 | C14b-1s | `20261025171400_mfin_c14b1s_source_presets.sql` | `mfin_c14b1s_01_source_presets_PROPOSED.sql` | `28a664f4eaeaa5f0e2b8052914219ffd` |
| 15 | C14b-7a | `20261025171500_mfin_c14b7a_posting_date.sql` | `mfin_c14b7a_01_posting_date_PROPOSED.sql` | `0fcbfcc862e25a72b7529be811015cba` |
| 16 | C14b-7b | `20261025171600_mfin_c14b7b_reversal_dates.sql` | `mfin_c14b7b_01_reversal_dates_PROPOSED.sql` | `71a6f4046c366c13557cabeda4a428c2` |
| 17 | C14b-7c | `20261025171700_mfin_c14b7c_import_true_dates.sql` | `mfin_c14b7c_01_import_true_dates_PROPOSED.sql` | `b9d1df0d6bb3b1c095630972e4339a2d` |
| 18 | C14b-6f | `20261025171800_mfin_c14b6f_import_center_flag.sql` | `mfin_c14b6f_01_import_center_flag_PROPOSED.sql` | `09ca9d819ac1a725d2665708752cd61b` |
| 19 | C16-1 | `20261025171900_mfin_c16_1_document_period_covers.sql` | `mfin_c16_1_01_document_period_covers_PROPOSED.sql` | `cf81ead465f110734e2ecb72706b5e93` |
| 20 | C16-2 | `20261025172000_mfin_c16_2_org_today.sql` | `mfin_c16_2_01_org_today_PROPOSED.sql` | `1bf8a8ea4492211a148e76fac8f40394` |
| 21 | C16-3 | `20261025172100_mfin_c16_3_migration_run_commit_lock.sql` | `mfin_c16_3_01_migration_run_commit_lock_PROPOSED.sql` | `111dd5d2422bf0ae338c2f7c6ca288ea` |
| 22 | C16-4 | `20261025172200_mfin_c16_4_missing_integrity_rules.sql` | `mfin_c16_4_01_missing_integrity_rules_PROPOSED.sql` | `8115a892bc0743bf0b89d53dde1be934` |
| 23 | C16-5 | `20261025172300_mfin_c16_5_dormant_cross_app_grants_off.sql` | `mfin_c16_5_01_dormant_cross_app_grants_off_PROPOSED.sql` | `fe26493f26f4fe748c6f34591d5ffced` |
| 24 | C14b-6 | `20261025172400_mfin_c14b6_retire_old_import.sql` | `mfin_c14b6_01_retire_old_import_PROPOSED.sql` | `8e9a138f4dc13a33db30aadbcfa5ed70` |

- **Order** is the owner's (2026-10-25). It differs from the first record in one place: C10b went before C13.
- **C2b** is the owner's hand-run file (header says it is not meant to be replayed). It is idempotent: on a fresh database it
  only adds missing `role_application` rows.
- **C16-5** changes grant rows under the owner's explicit, one-off exception to the WFO no-grant-change rule; on a fresh
  database its preflight refuses unless exactly those 367 / 1 / 1 grants exist.
- **C16-5's liveness check** counts its ledger through `query_to_xml` inside a CASE, so the record refuses by name (instead of
  failing to parse) where the ledger does not exist.

## go-live 01 — one-row record — DONE

**Recorded in production 2026-10-26** (owner's reviewer): `20261025172500 mfin_golive_01_admin_screens`, now the latest
version. The two copies were then moved (git mv, byte for byte) into `supabase/migrations/` and `supabase/rollbacks/`.

| Version | Staged copy (in `migrations/`) | Original | md5 |
|---|---|---|---|
| `20261025172500` | `20261025172500_mfin_golive_01_admin_screens.sql` | `mfin_golive_01_admin_screens_PROPOSED.sql` | `8065ee7ee2b7b3fad7f111eb24fd641b` |

Rollback copy: `rollbacks/20261025172500_mfin_golive_01_admin_screens_rollback.sql` (md5 `b2780c1f9aeade4a97b11c0979d4b207`,
equal to `ats-adoption/rollbacks/mfin_golive_01_admin_screens_PROPOSED_rollback.sql`).

Order: `mfin_migration_record_golive01_VERIFY.sql` → `mfin_migration_record_golive01_PROPOSED.sql` → VERIFY again → then
`git mv` the two copies into `supabase/migrations/` and `supabase/rollbacks/`. The record refuses unless
`20261025172400` (the 24-file record) is recorded, this version and name are not, nothing is recorded above
`20261025172500`, and go-live 01's ledger holds its 50 rows. It warns about anything recorded between 172400 and 172500.
