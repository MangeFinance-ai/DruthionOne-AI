-- STUB ONLY — never apply to a real project; it is not a migration. Loaded only on the 97/98 scratch databases
-- (run_all.sh: ${DB}_g5, ${DB}_g5ro), right before the pre-97 snapshot. 00_stub_platform.sql is left untouched.
-- The toy wfo.wfo_employee has only employee_id. 97's fn_record_handoff checks the employee belongs to the caller's
-- organization, so the toy gets the live column it reads (live: organization_id bigint NOT NULL, checked 2026-11-17).
-- The table is empty on these databases, so NOT NULL is safe.
alter table wfo.wfo_employee
  add column if not exists organization_id bigint not null references admin.organization(organization_id);
