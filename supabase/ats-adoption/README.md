# ATS adoption (2026-10-02): what these files are

## Provenance (traced read-only)

These three migrations were applied to the live database by Lovable's agent in an earlier session.
The applied SQL was committed to the repository, and five minutes later that same session deleted
it from the repository:

| Version | Applied | Added in | Deleted in |
|---|---|---|---|
| `20261002022033_fbaedf64…` | 02:20 UTC | `aa78db9` | `36e3fd4` (02:49 UTC) |
| `20261002024139_3b987108…` | 02:41 UTC | `facd015` | `36e3fd4` |
| `20261002024330_9a669bd7…` | 02:43 UTC | `cbc5451` | `36e3fd4` |

All seven commits are on `origin/uday` and `origin/dtsOne-mfin-wfo-Sep25`. The deletion removed the
migration files but did **not** roll the database back, so the ledger and the repository no longer
matched.

## Adopted, never re-apply

The three files in `supabase/migrations/` were restored byte-for-byte from those commits. The MD5 of
each file equals the MD5 of `array_to_string(statements, '')` for that version in
`supabase_migrations.schema_migrations`:

- `20261002022033`: `d22e34692bd6f3d48f639bf1b5551b71`
- `20261002024139`: `11bcdf5dd5f9077fd94971d4114600eb`
- `20261002024330`: `02d101392632375ba322bdd06f004b11`

These versions are already in the live ledger. They must never be applied again.

## Rollbacks (`supabase/rollbacks/2026100202*_rollback.sql`): not run

Every rollback refuses to run if any `wfo_ats_*` row exists. Run them in reverse order. The
`022033` rollback also refuses while organization deletion still references the recruiting tables.

## Proposed, not applied, each awaiting approval

- ~~`01_ats_hardening_PROPOSED.sql`~~ APPLIED 2026-10-05 by the owner in the Supabase SQL Editor
  as `supabase/migrations/20261005120000_wfo_ats_hardening.sql` (identical copy; the file records
  its own ledger row `20261005120000`), rollback in `supabase/rollbacks/` and `rollbacks/`.
  Read-only pre-apply check: `01_check_before.sql`.
  - revokes execute from public, anon and authenticated on the five `fn_ats_*` trigger functions;
  - teaches `admin.fn_delete_organization_cascade` about the seven tables. Its preflight checks the
    live body's fingerprint before anything changes;
  - revokes `fn_ats_decide_offer` from public, anon and authenticated (it cannot succeed under the
    `024139` guard; Phase C replaces it).
  - `01_cascade_live_vs_proposed.diff`: unified diff of the live function against the proposal.
- ~~`02_interface_code_fix_PROPOSED.sql`~~ APPLIED 2026-10-02 as
  `supabase/migrations/20261002175954_2a25cf11-6c0b-4b47-9e30-c01bea0ad2db.sql` (ledger statements
  md5 `afbbad6433c29c7a850c78b4837fffc3` == file), rollback in `supabase/rollbacks/`. `wfo_project`
  only: SELECT/INSERT/UPDATE on `WFO_RES_PROJECT`; DELETE stays on `WFO_PROJECTS` (inactive).
  Deferred, mappings in the migration header: leave, requirements, onboarding, knowledge.
- `04_wfo_lifecycle_approvals_PROPOSED.sql` — **approved by the owner 2026-10-18**, promoted
  byte-for-byte to `supabase/migrations/20261018090000_wfo_lifecycle_approvals.sql` (rollback in
  `supabase/rollbacks/20261018090000_wfo_lifecycle_approvals_rollback.sql`). **Applied to the live
  database by the owner on 2026-10-18** (confirmed by this session via read-only query). Fills the
  `<PendingBackend>` gap in `LifecyclePage.tsx`: "requesting task approvals have
  no server function yet." Adds `wfo.fn_request_lifecycle_task_approval`,
  `wfo.fn_decide_lifecycle_task_approval` (decision values lowercase `approved`/`rejected`,
  rejection requires a reason, per `docs/wfo-specs/WFO-RULES.md`), and replaces
  `wfo.fn_pending_approvals` to add a `lifecycle_tasks` key (preflight checks the live body's
  fingerprint `6ecda154be635ababa645271ce8ed63d` first — the two existing keys are untouched). This
  is what `fn_my_tasks`/My Tasks' Approvals tab and the inline Approve/Reject on a Needs-Approval
  board task will call. Rollback restores the pre-change `fn_pending_approvals` body and drops the
  two new functions; it does not delete any approval rows already decided.
- `05_wfo_lifecycle_evidence_link_PROPOSED.sql` — **approved by the owner 2026-10-18**, promoted to
  `supabase/migrations/20261018100000_wfo_lifecycle_evidence_link.sql` (rollback in
  `supabase/rollbacks/20261018100000_wfo_lifecycle_evidence_link_rollback.sql`). **Applied to the
  live database by the owner on 2026-10-18** (confirmed by this session via read-only query). Fills the other
  `<PendingBackend>` gap in `LifecyclePage.tsx`: "Linking submitted evidence to a requirement... has
  no server function yet." Adds `wfo.fn_link_lifecycle_evidence`, which
  `wfo.fn_lifecycle_requirement_satisfied` (already live, unchanged) was always waiting to see rows
  from. Rollback drops the function only; it does not delete any evidence links already made.
- `06_wfo_onboarding_offboarding_interfaces_PROPOSED.sql` — **approved by the owner 2026-10-18**,
  promoted to `supabase/migrations/20261018110000_wfo_onboarding_offboarding_interfaces.sql`
  (rollback in
  `supabase/rollbacks/20261018110000_wfo_onboarding_offboarding_interfaces_rollback.sql`).
  **Applied to the live database by the owner on 2026-10-18** (confirmed by this session via
  read-only query: `WFO_HR_ONBOARDING` and `WFO_HR_OFFBOARDING` both exist with `status = true`;
  `WFO_HR_LIFECYCLE`, interface_id 68, is now `status = false`). Owner
  decision: Onboarding and Offboarding become two separate top-level interfaces under People
  instead of one page toggling direction. Adds `WFO_HR_ONBOARDING` (`/wfo/people/onboarding`) and
  `WFO_HR_OFFBOARDING` (`/wfo/people/offboarding`), both `component_key = 'wfo.onboarding'` (the
  existing shared host — no new component_key, per CLAUDE.md rule 5); retires `WFO_HR_LIFECYCLE`
  (interface_id 68, `status = false`, not deleted). **Does not grant either new interface to any
  role** — `admin.role_interface_privilege` is off limits here (WFO-RULES.md); the file's footer
  has the read-only query to find who held `WFO_HR_LIFECYCLE` so the owner can grant the same roles
  the two new codes. **Confirmed still outstanding** (read-only query, 2026-10-18): zero
  `role_interface_privilege` rows exist yet for either new interface code, while
  `WFO_HR_LIFECYCLE` still holds rows for ADMIN, HRADMIN, PLATFORM_ADMINISTRATOR and WFO_ADMIN —
  this is the live gap that broke lifecycle actions in production; see `08` below for the backend
  half of the fix and the owner's remaining grant step. Rollback deletes the two new rows and
  reactivates `WFO_HR_LIFECYCLE`.
- `07_wfo_my_general_tasks_PROPOSED.sql` — **approved by the owner 2026-10-18**, promoted to
  `supabase/migrations/20261018120000_wfo_my_general_tasks.sql` (rollback in
  `supabase/rollbacks/20261018120000_wfo_my_general_tasks_rollback.sql`). **Applied to the live
  database by the owner on 2026-10-18.** Fills the
  last My Tasks gap: a function to list the caller's own ad-hoc HR work (`wfo_task` rows with
  `source_code = 'MANUAL'`) for the Tasks tab's General category. Adds
  `wfo.fn_my_general_tasks()`, visible to: the assignee themselves, their manager, or anyone
  holding `WFO_TASKS` READ (the same org-wide reach the live `wfo_task_select` RLS policy already
  grants on MANUAL rows). Verified live and noted in the file: the local migration snapshot for
  `wfo_task` is stale -- the column is `assigned_employee_id` (FK to `wfo_employee`), not
  `assigned_person_id`/`wfo_person`. Payroll is explicitly out of scope here (see below). Rollback
  drops the function only.
- `08_wfo_lifecycle_privilege_codes_PROPOSED.sql` — **written 2026-10-18, awaiting owner
  approval.** Diagnosed root cause of the "live is broken" regression reported after `06`/`07`
  went live: the seven lifecycle SQL functions (`fn_start_employee_journey`,
  `fn_complete_lifecycle_task`, `fn_assign_lifecycle_task`, `fn_request_lifecycle_task_approval`,
  `fn_decide_lifecycle_task_approval`, `fn_link_lifecycle_evidence`, `fn_pending_approvals`) all
  check privilege against the hardcoded array `['WFO_HR_LIFECYCLE']` only — confirmed by reading
  every live body with `pg_get_functiondef` on 2026-10-18 — while the frontend's new
  direction-aware onboarding/offboarding pages check the new `WFO_HR_ONBOARDING`/
  `WFO_HR_OFFBOARDING` codes client-side. Verified `fn_effective_interface_privileges`'s explicit
  `granted` CTE does not filter on `application_interface.status`, so `WFO_HR_LIFECYCLE`'s
  existing role grants still resolve even with that interface's own `status = false` — the break
  is the frontend gate having zero grants on the two new codes, not a backend/status problem.
  Widens all seven functions' privilege arrays to
  `['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING']` (additive — the old code stays)
  so the backend accepts whichever code the frontend's gate passed. **Does not, and cannot, fix
  the other half**: the owner still needs to grant `WFO_HR_ONBOARDING`/`WFO_HR_OFFBOARDING` to the
  same four roles that hold `WFO_HR_LIFECYCLE` (ADMIN, HRADMIN, PLATFORM_ADMINISTRATOR,
  WFO_ADMIN) via `admin.role_interface_privilege` — off limits to any file here per
  WFO-RULES.md; the read-only query to find the exact rows to mirror is in this file's own
  footer and in `06`'s. Recommends against applying the user's separately-proposed stopgap
  `20261018130000_wfo_hr_lifecycle_hidden_privilege_anchor.sql` (reactivating `WFO_HR_LIFECYCLE`
  hidden from nav): it doesn't address the frontend pages gating on the new codes, and masks
  the real gap (the missing grants) rather than closing it. Preflight checks `WFO_HR_ONBOARDING`/
  `WFO_HR_OFFBOARDING` exist and fingerprints the live `fn_pending_approvals` body
  (`c4d57ffe706240269f801be4c588ce33`, read live 2026-10-18) before changing it. Rollback in
  `supabase/ats-adoption/rollbacks/08_wfo_lifecycle_privilege_codes_PROPOSED_rollback.sql`
  restores all seven functions to their pre-`08` bodies (narrower `['WFO_HR_LIFECYCLE']` array
  only); it does not touch `role_interface_privilege` or any data row either.
- `09_wfo_lifecycle_task_status_PROPOSED.sql` — **written 2026-10-18, awaiting owner
  approval.** Adds `wfo.fn_set_lifecycle_task_status(uuid,text)`, the missing persisted write
  behind the redesigned task board's To do ↔ Doing movement. It accepts only `open` and
  `in_progress`; completion stays in `fn_complete_lifecycle_task`, and Needs approval stays
  derived from a real pending approval row. The function admits the assigned employee or a holder
  of lifecycle UPDATE, refuses inactive journeys/final tasks, and checks installed dependencies
  before work starts. Rollback drops only the function; it deliberately does not rewrite task
  statuses already recorded through it. `09` is the new start-work write only; `08` and the
  owner's grants for the two direction-specific interface codes are still required for the
  existing completion, approval and evidence-link functions used by the same board.
- `10_wfo_employee_document_insert_acl_PROPOSED.sql` — **written 2026-10-18, awaiting owner
  approval.** Fixes the observed `permission denied for table wfo_employee_document` after an
  evidence file reaches Storage. The evidence RLS policies were present and correctly require
  active organization, password eligibility, `WFO_MY_TASK` CREATE and the caller's own employee
  row, but PostgreSQL checks the table ACL before RLS and `authenticated` lacked `INSERT`.
  Proposal 10 grants only table-level `INSERT` to `authenticated`; it grants no interface or role
  privilege and changes no policy. The browser now supplies the opaque document UUID and performs
  a plain INSERT, so upload does not depend on SELECT/RETURNING permission. Rollback revokes only
  that INSERT grant and keeps evidence rows/files. Local regression runner:
  `supabase/ats-adoption/tests/run_10_wfo_employee_document_insert_acl_local.sh`.
- Payroll was considered for My Tasks and then withdrawn by the owner (2026-10-18): approving a
  payroll run isn't a simple `wfo_payroll_run` status flip -- it depends on an employee
  benefits/deductions table (additions and deductions per employee) that doesn't exist yet and
  will be visible to the finance team specifically. That table and its approval flow are a
  separate, later piece of work; no proposed file here touches `wfo_payroll_run`.
- `09_wfo_onboarding_offboarding_seed_PROPOSED.sql` — **written 2026-10-18, awaiting owner
  approval.** Root cause of Templates showing empty and Start Onboarding/Start Offboarding
  failing with "no published template matches": organization 2 has zero rows in
  `wfo_process_template`. Seeds the twelve default playbooks (one per journey_type × country ×
  worker_type the product supports), their 341 tasks, 86 task dependencies, 71 document
  requirements and the 65 document types they reference, from the owner-provided seed JSON
  (`dts_onboarding_offboarding_seed.json`). All twelve are inserted `PUBLISHED` and
  `is_default = true`, matching the source exactly, so `fn_start_employee_journey`'s
  default-template lookup resolves for every onboarding/offboarding combination the UI can
  submit. Four of the source's document categories (`EXIT`, `EMPLOYMENT`, `BENEFITS`,
  `COMPLIANCE`) aren't in the live `wfo_document_type.category_code` CHECK and are remapped to
  `GENERAL`; nothing else about those documents changes. Preflight refuses to run if any of the
  twelve `template_code`s already exist for organization 2 (not safe to re-run) or if
  `wfo_process_template_task.task_kind` isn't where this file expects it. Postcheck asserts the
  exact row counts above. Does not seed `task_library`, `sample_people`, or any
  `wfo_employee_process` row -- only the catalog an HR admin picks a template from. Rollback in
  `supabase/ats-adoption/rollbacks/09_wfo_onboarding_offboarding_seed_PROPOSED_rollback.sql`
  deletes the twelve templates (cascading their tasks/dependencies/requirements) and then the 65
  document types; it refuses if any journey has actually been started from one of these
  templates or any employee has a real uploaded document of one of these types.

## Approved as repository files only (2026-10-02)

The three restored migrations and their rollbacks. They are already in the live ledger: never re-apply.

## Known no-op

`20261002024139`'s column-level `REVOKE UPDATE` is ineffective because `authenticated` holds
table-level UPDATE; only the trigger protects those fields. Phase 2 revokes table-level writes,
so no separate fix is planned.

Their rollbacks are in `rollbacks/`. This folder is outside `supabase/migrations/`, so nothing here
applies automatically.
