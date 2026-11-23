# Running the payroll SQL locally

Nothing here touches the live project. A throwaway PostgreSQL (embedded-postgres, version 18) on 127.0.0.1:54329 was used, with `local_run.mjs`
(needs the `pg` package, installed in a scratch folder, not in this repo). `local_stubs.sql` is a stand-in schema built from the live column lists
(`supabase/wfo-timesheets/discovery-output`) and the byte-exact live function snapshots in `../live-snapshots/`: a pass proves the SQL runs and
behaves as written, not that live matches (run each file's VERIFY on live for that).

Order for a full forward run:

```
local_stubs.sql
../live-snapshots/fn_mfin_build_ar_invoice_render_model.live.sql  fn_mfin_save_recurring_invoice_schedule.live.sql  fn_mfin_rip_generate.live.sql  fn_delete_organization_cascade.live.sql
local_fixtures.sql
../12_..._PROPOSED.sql  ../13_..._PROPOSED.sql  ../16_..._PROPOSED.sql  ../17_payroll_roles_REVIEW.sql
local_users.sql
../15_..._PROPOSED.sql  ../18_..._PROPOSED.sql  ../19_..._PROPOSED.sql  ../20_..._PROPOSED.sql  ../20b_..._PROPOSED.sql
13_payroll_functions_TEST.sql  18_template_type_TEST.sql      (then, in a fresh database: 20_download_TEST.sql, which generates October itself)
../payroll_final_audit_READONLY.sql   ../22_role_screen_lockdown_REVIEW.sql   (optional)
```
Rollbacks run in reverse (20b, 20, 19, 18, [delete PAYROLL_ADMIN holders], 17, 16, 15, 13, 12); the 18 and 20b rollbacks assert the restored function md5 equals the snapshot.

Last run (30 Oct 2026): every file, VERIFY and rollback executed; 13_payroll_functions_TEST 20 PASS lines, 18_template_type_TEST 7, 20_download_TEST 16; audit 11 of 12 OK (check 11 fails by design before file 22).
Not covered locally: the two patched invoice readers' behaviour (they use many tables the stub does not model), `check_payslip_lock()` (stubbed from its documented behaviour), RLS policies, and `fn_has_interface_privilege_in_org` (stubbed from role grants).

## RBAC files 24 and 26 (organization admin full access and its lock)

Stand-in schema `rbac_stubs.sql` (the repo's FULL_ACCESS expansion function, changed in one place so it also expands to APPROVE as production does, and the live grant validator, are spliced in), then the live migration
`../../migrations/20261009140000_global_role_auto_enablement.sql` run as written, then `rbac_seed.sql` (short stand-ins for fn_assign_access, the grant
core, onboarding, removal, organization delete). Same runner, new database each time:

```
rbac_stubs.sql ../../migrations/20261009140000_global_role_auto_enablement.sql rbac_seed.sql rbac_helpers.sql
../24_org_admin_full_access_REVIEW.sql  rbac_24_TEST.sql                        (41 PASS lines)
../26_org_admin_full_access_lock_REVIEW.sql  rbac_26_TEST.sql                   (44 PASS lines; every refusal and every allowed case)
chain: snap1, 24, snap2, 24, snap3 (second run changes nothing), VERIFY, 26, 26, rollback 26, rollback 24, snap4 (exact pre-24 state)
```
What the stand-in cannot prove: the live bodies of fn_assign_access / fn_is_valid_user_role_assignment / fn_protect_role_scope, other live triggers on
admin.user_role, RLS, and whether `admin.user_role.assigned_by_auth_user_id` is nullable (file 24 checks that itself and refuses to run if not).

## People data files 27 and 28 (pay, bank account, tax profile; cascade)

Run on the embedded Postgres after the full forward chain (12 to 20b), so file 28's md5 guard is checked against the real snapshot plus file 20b (it comes out as `e6ff9fc3587842252331fb4eec5b0fb8`, the value read live on 2 Nov 2026):

```
(chain 12..20b)  people_stubs.sql  ../27_payroll_people_data_PROPOSED.sql  ../27_payroll_people_data_VERIFY.sql  27_payroll_people_data_TEST.sql  ../28_payroll_people_cascade_PROPOSED.sql  ../28_payroll_people_cascade_VERIFY.sql
rollbacks: 28 then 27 (27 refuses while bank/tax rows exist; clear them, then it runs and restores the two compensation policies exactly)
```
`people_stubs.sql` models RLS and the five policies on wfo_employee_compensation, the mfin bank helpers (stub "encryption": real ones use pgcrypto and a key), wfo_department, and makes the privilege check SECURITY DEFINER as live. 75 PASS lines on 2 Nov 2026.
Not covered locally: the real encryption helpers' bodies, other live triggers on wfo_employee_compensation, and the live default privileges (file 27 revokes everything first so it does not depend on them).

## Interface rows and grants files 29 and 30 (Compensation menu entries)

Run inside the RBAC chain so the automatic admin grants of files 24 and 26 are exercised by a REAL insert:

```
rbac_stubs.sql ../../migrations/20261009140000_global_role_auto_enablement.sql rbac_seed.sql rbac_helpers.sql compensation_rbac_extra.sql
../24_org_admin_full_access_REVIEW.sql  ../26_org_admin_full_access_lock_REVIEW.sql  ../29_payroll_compensation_interfaces_PROPOSED.sql  ../29_..._VERIFY.sql  ../30_payroll_compensation_grants_REVIEW.sql  ../30_..._VERIFY.sql
rollbacks: ../rollbacks/30_..._rollback.sql then ../rollbacks/29_..._rollback.sql
```
`compensation_rbac_extra.sql` models module 11 (People), WFO_HR_EMPLOYEE = 70, WFO_HR_EMP_COMPENSATION = 133, HRADMIN (FULL_ACCESS on 133) and HRMANAGER. Result on 2 Nov 2026: WFO_ADMIN received FULL_ACCESS, PUBLISH, DOWNLOAD, IMPORT, EXPORT on each of the three new rows and the per-screen user_role rows for its holders; ORG_ADMIN and MFIN_ADMIN received nothing (other applications: the grant validator). Not proven locally: the live trigger bodies (the stand-in runs the real files 24 and 26 against stub tables).

## Run payroll files 31 to 34 (readiness, label, single approver, Run payroll menu row)

Readiness and approver tests run on the embedded Postgres after the full forward chain (12..20b), `people_stubs.sql` and file 27:

```
(chain 12..20b)  people_stubs.sql  ../27_payroll_people_data_PROPOSED.sql  ../31_payroll_readiness_PROPOSED.sql  31_33_payroll_run_setup_TEST.sql  ../33_payroll_single_approver_PROPOSED.sql  33_payroll_single_approver_TEST.sql
rollbacks: ../rollbacks/33_..._rollback.sql (restores md5 78b7136de226f8faf54605974eef1971, as the file-13 text produces locally) then ../rollbacks/31_..._rollback.sql
```
20 PASS lines on 2 Nov 2026 (readiness as a user holding only MFIN READ with no secret in the result; another organization 42501; month 23514; password session 28000; BEFORE file 33 an ORG_ADMIN is refused on their own run; AFTER it they approve it, a non-admin generator is still refused, a second person approves as before, a user without APPROVE is refused, an ORG_ADMIN of another organization is no exception).
File 32 runs in the same chain. File 34 runs in the RBAC chain like 29 (`payroll_run_rbac_extra.sql` models module 26 and the interface columns); MFIN_ADMIN received FULL_ACCESS, PUBLISH, DOWNLOAD, IMPORT and EXPORT on the new row, PAYROLL_ADMIN and the other admin roles nothing.
Not proven locally: the live bodies of fn_session_account_usable (stubbed true), mfin.fn_mfin_can_reveal_bank (the model for the ORG_ADMIN check; not in the repo), and the live approve function itself (its md5 equals the file-13 text's md5 locally, which is what the guard assumes).

## S3 to S6 (files 35 to 40, 2 Nov 2026)

Chain: `runall.sh` (12..20b), `people_stubs.sql`, 27, 28, 31, `payroll_s3_s6_helpers.sql` (roles T_RO / T_FULL / T_NOEXPORT, users f1..f5, orgs 190 EUR and 191 USD), then per file:
`35` + `tests/35_payroll_home_summary_TEST.sql`; `36` + `tests/36_payroll_calendar_TEST.sql`; `payroll_s5_stubs.sql` + `37` + `tests/37_payroll_reports_TEST.sql` (49 PASS; stubs the live `mfin.fn_mfin_bank_decrypt` and `mfin.fn_mfin_can_reveal_bank` with the owner's stated rule); `38` + `tests/38_payroll_statutory_TEST.sql` (62 PASS); `36, 38, 39` + `tests/39_payroll_setup_statutory_cascade_TEST.sql`.
File 39's md5 guard (4f445e2b...) passes locally after file 28, so the stand-in reproduces the live cascade text. The full cascade is not executed locally: the four delete lines are cut from the patched text and run.
File 40 runs in the RBAC chain: `rbac_helpers.sql 24_..._REVIEW.sql 26_..._REVIEW.sql payroll_run_rbac_extra.sql 40_... 40_..._VERIFY.sql`; MFIN_ADMIN received FULL_ACCESS, PUBLISH, DOWNLOAD, IMPORT and EXPORT on all four rows; WFO_ADMIN, ORG_ADMIN and PAYROLL_ADMIN nothing.
Not proven locally: the live bodies of the two mfin helpers above, the live `fn_session_account_usable`, the live decrypt signature, and the live table API grants.
