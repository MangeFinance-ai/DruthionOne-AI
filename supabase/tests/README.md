# ATS command tests (scratch database only)

**What this proves:** the logic and permission checks of `ats-adoption/73_ats_commands_PROPOSED.sql` (unapplied; 74 and 75 follow it, see `run_all.sh`) against **stubbed** platform helpers (`00_stub_platform.sql`). It says nothing about production's real RLS, real roles, real `admin.*` helpers or real grants. Never run any of these files against a real Supabase project. `00_stub_platform.sql` is not a migration.

## (a) Single-session suite with psql

Target: an empty scratch Postgres (15+) with **no** Druthion platform installed. The stub creates `auth`, `admin`, `mfin`, `wfo` and the roles. Connect as a superuser named `postgres`, because the verify script requires functions owned by `postgres`.

```sh
DB=postgres://postgres@localhost:5432/ats_scratch
psql "$DB" -v ON_ERROR_STOP=1 -f supabase/tests/00_stub_platform.sql
psql "$DB" -v ON_ERROR_STOP=1 -f supabase/migrations/20261113224424_ats_core_schema.sql
psql "$DB" -v ON_ERROR_STOP=1 -f supabase/ats-adoption/73_ats_commands_PROPOSED.sql
psql "$DB" -v ON_ERROR_STOP=1 -f supabase/tests/10_fixtures.sql
psql "$DB" -v ON_ERROR_STOP=1 -f supabase/tests/ats_commands_test.sql
psql "$DB" -v ON_ERROR_STOP=1 -f supabase/ats-adoption/73_ats_commands_VERIFY.sql
```

Expected output: 15 rows reading `PASS: <name>`, then `ats_commands verify OK`. A failing expectation raises, and `ON_ERROR_STOP` stops at the first one. Drop the flag if you want to see every failure; the later tests depend on the earlier ones, so failures after the first may cascade. The tests share state and must run in file order. To rerun, drop and recreate the database.

## (b) Two-terminal concurrency procedures (manual; not automated)

Load the files from (a) up to and including `10_fixtures.sql` on a fresh database. Do **not** run `ats_commands_test.sql`, because it consumes the quota and sends the submission. Open two psql sessions, T1 and T2.

### Quota contention

The fixture quota is opening `0000000a-…-000000000010`, vendor `0000000a-…-000000000001`, limit 2, consumed 0, revision 1.

```sql
-- T1
begin;
set local role authenticated;
select set_config('request.jwt.claim.sub', 'aaaaaaaa-0000-0000-0000-000000000001', true);
select ats.fn_reserve_vendor_quota('0000000a-0000-0000-0000-000000000010','0000000a-0000-0000-0000-000000000001',1);
-- returns {"consumed": 1, "limit": 2, "revision": 2, ...}; leave the transaction open

-- T2 (same three setup lines, then)
select ats.fn_reserve_vendor_quota('0000000a-0000-0000-0000-000000000010','0000000a-0000-0000-0000-000000000001',1);
-- BLOCKS on the quota row's FOR UPDATE lock

-- T1
commit;

-- T2 now returns:
-- ERROR:  Quota was changed by someone else; reload and try again.   (SQLSTATE 40001)
rollback;
```

Repeat the race with the expected revision at 2 in both sessions. T1 commits consumed=2. T2 then gets `40001`, because the revision is now 3. Next, a single call with revision 3 gets `55000 Vendor quota exhausted.`. Final check, as postgres:

```sql
select consumed_count, quota_limit from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000040';
-- consumed_count = 2, quota_limit = 2   (never above the limit)
```

### Concurrent send with the same idempotency key

You need a READY submission. Either run the RTR, transition and prepare steps from `ats_commands_test.sql` by hand, or create one as postgres. Then:

```sql
-- T1
begin; set local role authenticated;
select set_config('request.jwt.claim.sub', 'aaaaaaaa-0000-0000-0000-000000000001', true);
select ats.fn_send_submission('<sub id>', 1, '11111111-1111-1111-1111-111111111111');   -- "replayed": false; leave open
-- T2 (same setup)
select ats.fn_send_submission('<sub id>', 1, '11111111-1111-1111-1111-111111111111');   -- BLOCKS
-- T1
commit;
-- T2 returns the same submission with "replayed": true and the same correlation_id; no error
commit;
```

Check, as postgres: `select count(*) from ats.submission_event where submission_id = '<sub id>';` must return **1**. The same race with a different key in T2 must give `55000 Submission was already sent.` after T1 commits.

## (c) Limits

- The admin helpers are toy versions: membership-based active org, a must-change flag, and a flat interface grant table. Super-admin bypass and the role layers are not modelled.
- The `anon`, `authenticated` and `service_role` roles are created bare. They do not carry Supabase's default privileges.
- The automated suite is single-session. Lock and blocking behaviour is covered only by the manual procedures in (b).

## (d) Gate 1 (90-93) and 99 — automated by `run_all.sh`

All PROPOSED, applied nowhere. `ATS_DB=<name> bash supabase/tests/run_all.sh` (container `ats-pg`, never `ssn-postgres`)
builds every database below from scratch, prints one line per file (`N pass / M fail` for `*_test.sql`, `verify OK`
for VERIFYs), keeps transcripts in the temp dir it prints last, and exits non-zero on the first failure.

| Migration | Files | Tests |
|---|---|---|
| 90 vendor list | `ats-adoption/90_ats_vendor_list_{PROPOSED,VERIFY}.sql`, `rollbacks/90_..._rollback.sql` | `ats_vendor_list_test.sql` (4; defines the `g1_test` helpers every later file reuses) |
| 91 interview cancel/reschedule | `91_ats_interview_cancel_reschedule_*` | `ats_interview_cancel_reschedule_test.sql` (6) |
| 92 RTR revoke + quota release | `92_ats_rtr_revoke_quota_release_*` | `ats_rtr_revoke_quota_release_test.sql` (5), `concurrency/run_release_quota.sh`, `concurrency/run_revoke_rtr.sh` |
| 93 candidate identity freeze | `93_ats_candidate_identity_freeze_*` | `ats_candidate_identity_freeze_test.sql` (5) |
| 99 send refuses revoked RTR + `fn_withdraw_ready_submission` | `99_ats_send_guard_withdraw_ready_*` | `ats_send_guard_withdraw_ready_test.sql` (6), `ats_send_guard_withdraw_ready_rollback_test.sql` (2) |

Databases (each fresh; the 73-79 runs `${DB}` / `${DB}_ro` are described in (a) and the script header):

- `${DB}_g1`: base (`00_stub_platform.sql`, `05_stub_mfin_vendor_columns.sql`, core, 73, 74, 75, 78, 79, `10_fixtures.sql`,
  `ats_g1_pre_snapshot.sql`) -> 90..93 each apply + VERIFY + test -> rollbacks 93, 92, 91, 90 WITH audit rows ->
  `ats_g1_rollback_test.sql` (2) -> re-apply 90..93 + VERIFY -> `concurrency/run_release_quota.sh`.
- `${DB}_g1ro`: base -> 90..93 -> rollbacks -> `ats_g1_rollback_test.sql` (state equals the pre-90 snapshot) -> re-apply.
- `${DB}_g99`: base -> 90..93 with their tests -> `ats_g99_pre_snapshot.sql` -> 99 + VERIFY -> 99 test -> 99 rollback
  WITH `SUBMISSION_WITHDRAWN` rows -> 99 rollback test (CHECKs stay widened, rows unchanged, `fn_send_submission` = 74 md5)
  -> 99 re-apply + VERIFY -> `concurrency/run_revoke_rtr.sh`.
- `${DB}_g99ro`: base -> 90..93 -> pre-99 snapshot -> 99 -> rollback -> 99 rollback test (state equals pre-99, CHECKs
  back to the 92 text) -> 99 -> rollbacks **99, 93, 92, 91, 90** -> `ats_g1_rollback_test.sql` (state equals pre-90).

Stubs and snapshots (not migrations): `05_stub_mfin_vendor_columns.sql` adds the live `mfin.vendor` columns 90 reads
(plus two sensitive stand-ins); `ats_g1_pre_snapshot.sql` records `g1_pre.state()` before 90; `ats_g99_pre_snapshot.sql`
records `g1_pre.snap99` and the full `ats` privilege dump `g1_pre.priv99` before 99.

Overrides for mutation checks (point at a copy OUTSIDE the repo): `MIG_VENDOR_LIST`, `MIG_IV_CANCEL`, `MIG_RTR_QUOTA`
(also reaches both race scripts' DBs), `MIG_FREEZE`, `MIG_SEND_GUARD` (99); plus the older `MIG_COMMANDS`, `MIG_GAPS`,
`MIG_FIXES`, `MIG_RATES`, `MIG_WRITE_PATHS`.

Rollback order: 99, 93, 92, 91, 90. Never re-run 79 after 91 (79's preflight does not know the 91 CHECK text). Once a
99 audit row exists, 99's rollback keeps the widened CHECKs and 92 can no longer be re-applied after its own rollback
(92's preflight wants its exact text) — never roll back 92 then.

Concurrency scripts (real two-session races, each asserts its own outcome): `concurrency/run_release_quota.sh` (tag 7)
and `concurrency/run_revoke_rtr.sh` (tag 8; S1 revokes and holds 4 s, S2 revokes the same RTR 1 s later, blocks, then
returns `"replayed": true`; exactly one `RTR_REVOKED` audit row; reason is S1's). Both reuse `setup.sql` and
`session.sql`; `run_concurrency.sh` stays manual. This supersedes the "single-session only" note in (c) for these two.

## Gate 2 (PROPOSED, not applied)

### 94 interview panel (`94_ats_interview_panel_*`)
- Files: `ats_g94_pre_snapshot.sql` (state before 94), `ats_interview_panel_test.sql` (6 tests), `ats_interview_panel_rollback_test.sql` (2).
- run_all.sh: `${DB}_g2` (tests, rollback with INTERVIEW_PANEL_SET audit rows, re-apply) and `${DB}_g2ro` (no audit rows, rollbacks 94, 99, 93, 92, 91, 90, state equals pre-90). `MIG_PANEL` overrides 94 for mutation checks.
- Rollback order for Gate 1 + 94: 94, 99, 93, 92, 91, 90. 79 must never be re-run after 91.

### 95 private bucket ats-documents (`95_ats_documents_bucket_*`)
- Files: `06_stub_storage.sql` (a minimal storage schema: buckets, objects with RLS, foldername; loaded ONLY into the 95 scratch DBs),
  `ats_g95_pre_snapshot.sql`, `ats_documents_bucket_test.sql` (5 tests), `ats_documents_bucket_rollback_test.sql` (2).
- run_all.sh: `${DB}_g3` (bucket holds objects at rollback: it stays) and `${DB}_g3ro` (empty bucket deleted; state equals pre-95;
  then rollbacks 95, 94, 99, 93, 92, 91, 90). `MIG_DOCS` overrides 95. The stub proves the RLS rules; it does NOT prove real Storage
  (HTTP, signed URLs, mime/size enforcement).

### 96 SLA out of 79 (`96_ats_sla_out_of_79_*`) — DESTRUCTIVE
- Drops `ats.sla_clock` (with its rows) and eight SLA functions; refuses while rows exist unless the session ran
  `select set_config('ats.confirm_drop_sla_clock','yes',false);`. 79's own VERIFY/tests describe the SLA functions and are
  historical once 96 is applied. Do NOT re-apply 79 after 96; use 96's rollback (it recreates an EMPTY table and 79's text).
- Files: `ats_g96_pre_snapshot.sql`, `ats_sla_out_pre_test.sql` (creates real clocks first), `ats_sla_out_refused_test.sql`,
  `ats_sla_out_of_79_test.sql` (3), `ats_sla_out_of_79_ro_test.sql` (1), `ats_sla_out_of_79_rollback_test.sql` (1).
- run_all.sh: `${DB}_g4` (with data: refused run, confirmed run via a generated wrapper, audit CHECKs stay widened) and `${DB}_g4ro`
  (no data: CHECKs narrowed; rollbacks 96, 94, 99, 93, 92, 91, 90). `MIG_SLA_OUT` overrides 96. run_list also accepts
  `REFUSE:<file>` (must fail with ATS96_PRECONDITION).
- Rollback order for everything proposed: 96, 95, 94, 99, 93, 92, 91, 90.

## 90-99 are APPLIED live (2026-11-16)

Live order was 90, 91, 92, 93, 99, 94, 95, 96, 97, 98. Checked read-only on 2026-11-17: every one of the 43 `ats` functions on live has
the same `md5(pg_get_functiondef)` as a scratch database built from these files, except `fn_withdraw_ready_submission` (99), whose live
body lacks its two inline comments (behaviour identical). The two bodies the rollbacks pin by md5 (`fn_send_submission` for 99,
`fn_submit_scorecard` for 94) match live. File names keep `_PROPOSED` so the harness paths stay stable; each header says APPLIED.

### 97 handoff to Workforce (`97_ats_handoff_commands_*`) and 98 submission message + duplicate check (`98_ats_submission_message_duplicates_*`)
- Files: `07_stub_wfo_employee_org.sql` (adds the live `wfo.wfo_employee.organization_id` to the toy table; 97 reads it),
  `ats_g97_pre_snapshot.sql` / `ats_g98_pre_snapshot.sql` (functions, privileges, every `ats` index, the shape of `ats.submission`),
  `ats_handoff_commands_test.sql` (6), `ats_submission_message_duplicates_test.sql` (6), `ats_handoff_commands_rollback_test.sql` (2),
  `ats_submission_message_duplicates_rollback_test.sql` (2). Rollbacks: `rollbacks/97_..._rollback.sql`, `rollbacks/98_..._rollback.sql`.
- run_all.sh: `${DB}_g5` (with HANDOFF_* and SUBMISSION_MESSAGE_SET rows: 98 rollback keeps the action CHECK, 98 re-applies, then 98 and
  97 rollbacks keep the CHECKs and the handoff data) and `${DB}_g5ro` (no rows: each rollback restores its pre-snapshot exactly; then
  rollbacks 98, 97, 96, 95, 94, 99, 93, 92, 91, 90 -> pre-90). `MIG_HANDOFF` / `MIG_MSG_DUP` override 97 / 98.
- 98's rollback DROPS `cc_emails`, `subject`, `cover_letter` (stored messages are lost; a NOTICE counts them), like 91's rollback.
  97's rollback keeps every handoff value (they are core columns) and refuses while 98 is installed.
- Once a SUBMISSION_MESSAGE_SET row exists, 98's rollback keeps the 98 action CHECK and 97 cannot be re-applied after its own rollback.
- Mutation checks (2026-11-17, copies outside the repo): 14 mutants, all caught at the g5 gate — 97: authorize at any stage, prefill
  start date from a non-accepted offer, employee from another organization, no "already linked" check, candidate not linked, authorize
  with READ, no unique index; 98: CC not lower-cased, no 180-day window, any candidate counted, message editable after send, no column
  grant, no replay, CC limit 6. Two survived the first run and the tests were strengthened: "any stage" (the no-offer refusal hid
  it; an INTERVIEW-stage application with an accepted offer now tests the stage alone) and "CC limit 6" (the table CHECK gives the same
  23514; the test now asserts the function's own message). The first run (4 in parallel) also tripped `concurrency/run_revoke_rtr.sh` for three mutants before g5
  ran; those three were re-run one at a time and caught at g5. The race scripts are timing-based: do not run suites in parallel.
- Rollback order for everything: 98, 97, 96, 95, 94, 99, 93, 92, 91, 90.

## 101 / 102 / 103 (PROPOSED 2026-11-17, NOT applied): Company Master, RTR policy, interviews without a submission

| File | What | Tests |
|---|---|---|
| `ats-adoption/101_ats_company_master_PROPOSED.sql` (+ `_VERIFY`, rollback in `rollbacks/`) | `ats.company` (CLIENT / VENDOR / BOTH, org-scoped, RLS, name unique per org). The five `vendor_id` columns now point at it (same uuid as the finance vendor where one existed); `job_opening.client_company_id`; `client_name` nullable (a draft needs no company); `fn_set_primary_contact`; three commands read the Company Master instead of `mfin.vendor` | `ats_company_master_test.sql` (5) |
| `102_ats_rtr_policy_PROPOSED.sql` | `ats.org_setting` (`rtr_required`, no row = NOT required), `org_setting_event` history, `fn_set_rtr_policy`; `fn_transition_stage` and `fn_prepare_submission` honour the policy; a revoked / expired RTR is never linked | `ats_rtr_policy_test.sql` (6) |
| `103_ats_candidate_interviews_PROPOSED.sql` | `interview.application_id` nullable; `candidate_id`, `opening_id`, `submission_id`, `interview_type`; `fn_schedule_candidate_interview`; the four commands that locked the application first skip it when there is none | `ats_candidate_interviews_test.sql` (6) |

Runner: `ONLY=_g7 bash supabase/tests/run_all.sh` runs just these (gates `g7` with data, `g7ro` without). Rollback tests (`ats_g101/102/103_rollback_test.sql`) compare every function body, CHECK, privilege, index, relation, column shape and foreign key with the pre-migration snapshot. Rollbacks refuse (named `ATS10x_ROLLBACK_BLOCKED`, nothing changes) while data exists that the old shape cannot hold.

Mutation checks (2026-11-17, 11 of 11 caught): 101 client-role rule off, primary demotion removed, `mfin_vendor_id` made writable, backfill of every finance vendor; 102 default flipped to required, transition ignores the policy, history row dropped; 103 double-booking check off, inactive-candidate check off, submission-of-another-candidate check off, application->candidate trigger off. Override with `MIG_COMPANY` / `MIG_RTR_POLICY` / `MIG_CAND_IV`.

**Apply order and approvals (each needs the owner's separate approval; never `supabase db push`):** 101, 102, 103 in that order, `*_VERIFY.sql` after each. Live precheck done read-only on 2026-11-17: all 15 text-edit points match the live function bodies exactly; live has 1 opening, 1 application, no vendor referenced (nothing to backfill). The screens tolerate the migrations not being applied yet (Openings and Interviews retry without the new columns); the Companies page and the new interview command need them.
