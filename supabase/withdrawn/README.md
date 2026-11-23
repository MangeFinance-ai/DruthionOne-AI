# Withdrawn WFO files (never applied, never committed) — 2026-09-24

These files were drafted for the WFO-10..12 batch and are **withdrawn** after the live
reconciliation capture (2026-09-23) showed a newer HR / self-service architecture on live.
They are kept here only as a record; nothing in this folder is a migration.

| File | Why withdrawn | Replaced by |
|---|---|---|
| `20260930210000_wfo_employee_documents.sql` (+ `_rollback.sql`) | Would `CREATE TABLE wfo.wfo_employee_document`, which already exists live with a different, resume-oriented design (`document_type` short_resume / detailed_resume, `WFO_MY_RESUME`). Must never run. | `migrations/20260930196000_wfo_hr_selfservice_baseline.sql` (adopts the live table) and `migrations/20260930198000_wfo_selfservice_security_hardening.sql` (grants, path contract, immutability, storage policies). |
| `wfo_employee_documents_verify.sql` | Verified the withdrawn design (`WFO_EMPLOYEE_DOCUMENTS`, `storage_object_path`). | `probes/wfo_selfservice_security_verify.sql`, `probes/wfo_backend_final_verify.sql` |
| `wfo_10_12_live_preflight.sql` | Assumed the retired interface codes (`WFO_RESOURCES`, `WFO_COMPENSATION`, ...). | `probes/wfo_reconciliation_live_preflight.sql` (before 196000) and `probes/wfo_interface_integrity_verify.sql` (before WFO-10R / WFO-12R) |

Document model decision (A): `wfo.wfo_employee_document` stays the resume store. Compliance
documents (`WFO_HR_DOC_COMPLIANCE`, currently "coming soon") need their own model later.

## Also withdrawn — 2026-09-26 (WFO-10R and WFO-12R, never applied)

Havi's branch `dtsOne-mfin-wfo-Sep25` (merged 2026-09-26) carries the migrations that built the
live HR model. Checked read-only on live 2026-09-26: `wfo.wfo_employee_compensation` and
`wfo.wfo_job_pay_band` exist (his `20260930130000_wfo_hire_employee_foundation.sql`), while
`wfo.fn_wfo_record_employee_compensation`, `wfo.fn_wfo_dashboard_metrics` and the
`WFO_HR_COMPENSATION` interface do not. So:

| File | Why withdrawn | What to do instead |
|---|---|---|
| `20260930200000_wfo_employee_compensation.sql` (+ `_rollback.sql`) | `CREATE TABLE wfo.wfo_employee_compensation` — the table already exists live with Havi's design (pay bands, hire flow). Must never run. Its version number also collides with Havi's `20260930200000_root_tenant_read_only_and_org_onboarding.sql`. | If a compensation RPC / dedicated permission is still wanted, write it against the live table. |
| `20260930220000_wfo_backend_closure.sql` (+ `_rollback.sql`) | Its preflight requires WFO-10R (`WFO_HR_COMPENSATION`), so it cannot apply. Version collides with Havi's `20260930220000_application_provisioning_admin_grant.sql`. | Its two useful parts — `wfo.fn_wfo_dashboard_metrics(org)` and the "no cross-tenant disclosure before RLS" guards on the WFO-04 linkage / WFO-02 hierarchy triggers — should be re-issued as a new migration under a free version number. |
| `wfo_employee_compensation_verify.sql`, `wfo_backend_closure_verify.sql`, `wfo_backend_final_verify.sql` | Verified the two migrations above (the final acceptance probe asserts WFO-10R / WFO-12R objects). Other probes still name `wfo_backend_final_verify.sql` in their header comments; read those as "the withdrawn acceptance probe". | Re-derive a whole-schema acceptance probe when the replacement migration exists. |


## Also withdrawn — 2026-10-06 (`app_user`-based access snapshot, never applied)

`20261006-app-user-snapshot/` holds `20261006100000_current_access_snapshot.sql`, its rollback and its test. The function required an active `admin.app_user`
row, which contradicts the decision to decommission `admin.app_user` (see `docs/APP-USER-DECOMMISSION-PLAN.md`). Its replacement is
`admin.fn_current_identity_and_access(p_organization_id)`, written in Stage 2 of that plan with no `app_user` dependency. The frontend files
(`access.service.ts`) and the validated tree query are reusable; the identity/profile and active-account logic are not.

Also in `20261006-app-user-snapshot/`: `20261006120000_administration_directory_exact_scope.sql` (+ rollback) and `20261006140000_role_convergence_and_default_personas.sql` (+ rollback).
Both were drafted before the decision to decommission `admin.app_user` and still read it. Their intent lives on, UUID-native, in `20261007105000_role_convergence_matrices`,
`20261007190000_uuid_native_employee_provisioning` and `20261007200000_employee_directories` (see `docs/APP-USER-DECOMMISSION-PLAN.md`). Never apply them.
