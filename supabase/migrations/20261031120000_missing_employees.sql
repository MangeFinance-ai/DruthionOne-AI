-- PROPOSED -- NOT APPLIED. Payroll build, file 25: the people who are missing from the Employees list.
-- Records itself in supabase_migrations.schema_migrations as 20261031120000 (name missing_employees). Idempotent: a second run creates nothing.
--
-- WHAT IT DOES
--   Creates one wfo.wfo_employee row per roster line below that is not already in that organization. No logins, no auth.users rows, no memberships, no roles,
--   and NO compensation rows: October stays 28,000 gross / 5,040 deductions / 22,960 net, and the "employees skipped (no compensation)" notice on the Generate
--   run goes from 9 to 15 (the six people below are active employees with no compensation).
--
-- THE ROSTER (edit ONLY this block). org_id is the organization the person belongs to. A NULL last_name means "not supplied": the placeholder defined once just
-- below is stored. Nothing else about a person is invented: work email, title, hire date, department, manager, phone and address are left empty.
--   * Udaya S: first name Udaya, last name S, exactly as given. WARNING: org 181 already has EMP-000003 Udaya Dwibhasyam. This file does NOT treat them as the same
--     person (the last names differ), so it will create a SECOND Udaya. If "Udaya S" is the same person as EMP-000003, delete that roster line before applying.
--   * A line whose last name is NULL is skipped when ANY employee of that organization already has that first name (case-insensitive): the safest reading of
--     "skip anyone already there by name" when the surname is unknown. The skipped names are printed as a NOTICE so you can add them by hand if they really are
--     different people.
--   To add people for org 178 (DTS LLC), add lines in the same shape, for example   (178, 'Jane', 'Doe', 'example only - delete')   (none are included: none were supplied).
--
-- THE PLACEHOLDER (one, defined once; every use is listed in the report): '(surname not supplied)' is stored as last_name for every roster line with a NULL last_name.
--   It is deliberately unmistakable on screen. Replace it with the real surname in Workforce > Employees > edit, or with an UPDATE per person.
--
-- WHY THIS IS NOT wfo.fn_provision_employee (decision, read from the repo; live bodies were not read in this session)
--   WFO-RULES says to use the canonical path, with login mode 'none' and a deterministic client_request_id. It cannot be used for these six people, for two reasons:
--   1. It needs a signed-in caller: it begins "if auth.uid() is null or admin.fn_caller_organization_id() is null then raise 'No active organization for the current
--      session.'" and then checks wfo.fn_can_provision_employee (WFO_HR_EMPLOYEE CREATE) for that caller. The SQL Editor has no auth.uid(), so it stops at the first line.
--   2. Its insert step, wfo.fn_create_employee_record, REFUSES a person without a work email ("Work email is required.") and without a hire date ("Hire date is
--      required."). Neither is known, and inventing either is not allowed. The in-app New Employee flow asks for the same two fields, so the app cannot create
--      these six either until someone types an email and a hire date for each. The app has NO bulk employee import (the Employees page offers New Employee, key,
--      settings and edit only), so there is no CSV route in the app.
--   The least-bad option, and the one with a precedent: the applied Stage 2 backfill (migration 20261007110000) wrote wfo.wfo_employee rows directly with hire_date
--   NULL, "a migration must not invent business history", the numbering trigger assigning employee_number, and a provenance log. This file does the same, the same way:
--     * the same insert columns the canonical record function writes (organization, names, employment_type 'employee', employment_status 'active'), nothing else;
--     * employee_number is NEVER supplied: the existing trigger wfo.fn_wfo_employee_assign_number assigns it;
--     * creation_request_id is a deterministic uuid per person (md5 of the org and the name), the same column the canonical path uses for replay, so a second run, or a
--       later in-app attempt with the same id, finds the person instead of duplicating;
--     * every row is logged in app_audit.missing_employees_log, and the rollback deletes only the rows in that log.
--   This is a TRANSITIONAL EXCEPTION. Record it next to the others in docs/WFO-PERSON-CREATION-PATHS.md (done in this commit). To use the canonical path instead: open
--   Workforce > Employees > New Employee for each person and type the email and hire date there; then delete the roster line here.
--
-- WHAT YOU MUST DO: review the roster (especially Udaya S), paste this file in the SQL Editor, then run 25_missing_employees_VERIFY.sql.
--
-- NOT VERIFIED (no live read): the live column list and constraints of wfo.wfo_employee beyond what the Stage 2 backfill and the discovery CSV show; whether other
-- triggers on wfo.wfo_employee create child rows (the whole file is one transaction and a failure rolls everything back); the existing employee names of org 181 beyond
-- EMP-000003 Udaya Dwibhasyam.

begin;

create temporary table _roster_cfg (placeholder_last_name text not null) on commit drop;
insert into _roster_cfg values ('(surname not supplied)');

create temporary table _roster (org_id bigint not null, first_name text not null, last_name text, note text) on commit drop;
insert into _roster (org_id, first_name, last_name, note) values
  (181, 'Hemant',  null, 'DTS PVT LTD'),
  (181, 'Teja',    null, 'DTS PVT LTD'),
  (181, 'Venkat',  null, 'DTS PVT LTD'),
  (181, 'Tejasri', null, 'DTS PVT LTD'),
  (181, 'Karthik', null, 'DTS PVT LTD'),
  (181, 'Udaya',   'S',  'DTS PVT LTD - might duplicate EMP-000003 Udaya Dwibhasyam');

do $preflight$
declare v_org bigint; v_missing text[] := '{}'; v_col text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261031120000') then
    raise notice 'MISSING_EMPLOYEES: ledger row 20261031120000 already exists; this run only fills anything still missing.';
  end if;
  foreach v_col in array array['organization_id','first_name','last_name','employee_number','employment_type','employment_status','creation_request_id'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = v_col) then v_missing := array_append(v_missing, v_col); end if;
  end loop;
  if cardinality(v_missing) > 0 then raise exception 'MISSING_EMPLOYEES_DRIFT: wfo.wfo_employee lacks column(s) %. Nothing was changed.', v_missing; end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'wfo' and p.proname = 'fn_wfo_employee_assign_number') then
    raise exception 'MISSING_EMPLOYEES_DRIFT: the numbering trigger function wfo.fn_wfo_employee_assign_number is missing, so employee_number could not be assigned. Nothing was changed.';
  end if;
  for v_org in select distinct org_id from _roster loop
    if not exists (select 1 from admin.organization o where o.organization_id = v_org and o.status) then
      raise exception 'MISSING_EMPLOYEES_DRIFT: organization % does not exist or is inactive. Nothing was changed.', v_org;
    end if;
  end loop;
  if exists (select 1 from _roster where btrim(first_name) = '' or (last_name is not null and btrim(last_name) = '')) then
    raise exception 'MISSING_EMPLOYEES_DRIFT: a roster line has an empty name. Nothing was changed.';
  end if;
end $preflight$;

create table if not exists app_audit.missing_employees_log (
  employee_id uuid primary key,
  organization_id bigint not null,
  creation_request_id uuid not null,
  first_name text not null,
  last_name text not null,
  last_name_is_placeholder boolean not null,
  created_at timestamptz not null default now()
);
alter table app_audit.missing_employees_log enable row level security;
revoke all on app_audit.missing_employees_log from public, anon, authenticated;

do $create$
declare r record; v_ph text := (select placeholder_last_name from _roster_cfg); v_last text; v_req uuid; v_id uuid; v_n integer := 0; v_skip integer := 0; v_hit text;
begin
  for r in select * from _roster order by org_id, first_name, last_name loop
    v_last := coalesce(r.last_name, v_ph);
    v_req := md5('missing-employees-25|' || r.org_id || '|' || lower(btrim(r.first_name)) || '|' || lower(btrim(v_last)))::uuid;
    select e.employee_number || ' ' || e.first_name || ' ' || e.last_name into v_hit
    from wfo.wfo_employee e
    where e.organization_id = r.org_id
      and (e.creation_request_id = v_req
           or (lower(btrim(e.first_name)) = lower(btrim(r.first_name))
               and (r.last_name is null or lower(btrim(e.last_name)) = lower(btrim(r.last_name)))))
    order by e.employee_number limit 1;
    if v_hit is not null then
      raise notice 'skipped (already in organization %): roster "% %" matches %', r.org_id, r.first_name, coalesce(r.last_name, '(no surname)'), v_hit;
      v_skip := v_skip + 1;
      continue;
    end if;
    insert into wfo.wfo_employee (organization_id, first_name, last_name, employment_type, employment_status, creation_request_id)
    values (r.org_id, btrim(r.first_name), btrim(v_last), 'employee', 'active', v_req)
    returning employee_id into v_id;
    insert into app_audit.missing_employees_log (employee_id, organization_id, creation_request_id, first_name, last_name, last_name_is_placeholder)
    values (v_id, r.org_id, v_req, btrim(r.first_name), btrim(v_last), r.last_name is null);
    v_n := v_n + 1;
  end loop;
  raise notice 'missing employees: % created, % skipped', v_n, v_skip;
end $create$;

do $postcheck$
declare v_bad bigint;
begin
  select count(*) into v_bad from app_audit.missing_employees_log l join wfo.wfo_employee e on e.employee_id = l.employee_id where e.employee_number is null or btrim(e.employee_number) = '';
  if v_bad > 0 then raise exception 'MISSING_EMPLOYEES_POSTCHECK: % new employee(s) have no employee_number. Rolling back.', v_bad; end if;
  select count(*) into v_bad from app_audit.missing_employees_log l join wfo.wfo_employee_compensation c on c.employee_id = l.employee_id;
  if v_bad > 0 then raise exception 'MISSING_EMPLOYEES_POSTCHECK: % compensation row(s) exist for new employees; none may. Rolling back.', v_bad; end if;
  select count(*) into v_bad from app_audit.missing_employees_log l join wfo.wfo_employee e on e.employee_id = l.employee_id
   where e.auth_user_id is not null or e.employment_status <> 'active' or e.organization_id <> l.organization_id;
  if v_bad > 0 then raise exception 'MISSING_EMPLOYEES_POSTCHECK: % new employee(s) differ from what was logged. Rolling back.', v_bad; end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261031120000', 'missing_employees') on conflict (version) do nothing;

commit;
