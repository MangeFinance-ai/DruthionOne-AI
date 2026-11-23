-- PROPOSED -- NOT APPLIED. Round 5 (file 69): an ORGANIZATION ADMIN may change their OWN pay, bank, tax, benefit enrollments and legal entity.
-- Records itself in supabase_migrations.schema_migrations as 20261112281000 (name org_admin_self_edit). Apply after files 54, 54a, 54d and 63.
-- OWNER'S DECISION (11 Nov 2026): "an organization admin edits anything, with FULL access, across the application". This REMOVES the separation-of-duties refusal
--   ("You cannot change your own ...", files 27, 54, 54a, 54d, 63) FOR ORG_ADMIN HOLDERS ONLY. Everyone else (HR admin, WFO admin, managers, employees) is refused exactly as before.
--   Every other check (privilege on the interface, same organization, reasons, approved-payroll-period lock, effective dating) is unchanged. The table-level policies (file 27) stay closed: the app writes through these functions.
--   It is a conscious widening of access (the file-27 rule existed so one person cannot move their own pay unseen); the audit trail of each save is unchanged.
-- NEW: wfo.fn_caller_is_org_admin(org) -> true when the caller is an active organization admin of that organization (admin.fn_org_admin_active_admins, file 24). Not callable by users.
-- HOW: the five live functions are re-created from their OWN live definition (pg_get_functiondef) with one textual change: the own-record guard
--   "<x> = auth.uid()" becomes "<x> = auth.uid() and not wfo.fn_caller_is_org_admin(<org>)". Each guard must occur EXACTLY ONCE in the live text or nothing is changed (drift check).
--   Nothing else in any body is touched, so this is correct whatever the live comments say (the repo text of fn_employee_compensation_save differs from production by one comment line).
-- Old definitions saved in wfo.c69_backup (the rollback re-runs them). ACLs are unchanged by CREATE OR REPLACE.
begin;

do $preflight$
declare r record; v_def text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112281000') then raise exception 'ORGSELF_DRIFT: ledger row 20261112281000 already exists; this file is already applied. Nothing was changed.'; end if;
  if to_regprocedure('admin.fn_org_admin_active_admins(bigint)') is null then raise exception 'ORGSELF_DRIFT: admin.fn_org_admin_active_admins is missing (file 24). Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_caller_is_org_admin(bigint)') is not null or to_regclass('wfo.c69_backup') is not null then raise exception 'ORGSELF_DRIFT: an object this file creates already exists. Nothing was changed.'; end if;
  for r in select * from (values
    ('wfo.fn_employee_compensation_save(bigint,uuid,jsonb,date,text)', 'v_emp.auth_user_id is not null and v_emp.auth_user_id = auth.uid()', 'p_organization_id'),
    ('wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)', 'v_login is not null and v_login = auth.uid()', 'v_org'),
    ('wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)', 'v_login is not null and v_login = auth.uid()', 'v_org'),
    ('wfo.fn_benefit_enrollment_save(uuid,uuid,jsonb)', 'v_login is not null and v_login = auth.uid()', 'v_org'),
    ('wfo.fn_set_employee_legal_entity(uuid,uuid)', 'v_login is not null and v_login = auth.uid()', 'v_org')
  ) v (sig, guard, org) loop
    if to_regprocedure(r.sig) is null then raise exception 'ORGSELF_DRIFT: % does not exist. Nothing was changed.', r.sig; end if;
    v_def := pg_get_functiondef(to_regprocedure(r.sig));
    if (length(v_def) - length(replace(v_def, r.guard, ''))) / length(r.guard) <> 1 then
      raise exception 'ORGSELF_DRIFT: the own-record guard "%" does not occur exactly once in %. Send the live definition. Nothing was changed.', r.guard, r.sig;
    end if;
    if v_def like '%fn_caller_is_org_admin%' then raise exception 'ORGSELF_DRIFT: % already mentions fn_caller_is_org_admin. Nothing was changed.', r.sig; end if;
  end loop;
end $preflight$;

create table wfo.c69_backup (name text primary key, def text not null);
revoke all on table wfo.c69_backup from public, anon, authenticated;
insert into wfo.c69_backup select v.sig, pg_get_functiondef(to_regprocedure(v.sig)) from (values
    ('wfo.fn_employee_compensation_save(bigint,uuid,jsonb,date,text)', 'v_emp.auth_user_id is not null and v_emp.auth_user_id = auth.uid()', 'p_organization_id'),
    ('wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)', 'v_login is not null and v_login = auth.uid()', 'v_org'),
    ('wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)', 'v_login is not null and v_login = auth.uid()', 'v_org'),
    ('wfo.fn_benefit_enrollment_save(uuid,uuid,jsonb)', 'v_login is not null and v_login = auth.uid()', 'v_org'),
    ('wfo.fn_set_employee_legal_entity(uuid,uuid)', 'v_login is not null and v_login = auth.uid()', 'v_org')
  ) v (sig, guard, org);

create function wfo.fn_caller_is_org_admin(p_org bigint) returns boolean
language sql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp' as $f$
  select auth.uid() is not null and exists (select 1 from admin.fn_org_admin_active_admins(p_org) a where a.auth_user_id = auth.uid())
$f$;
revoke all on function wfo.fn_caller_is_org_admin(bigint) from public, anon, authenticated;

do $patch$
declare r record; v_def text;
begin
  for r in select * from (values
    ('wfo.fn_employee_compensation_save(bigint,uuid,jsonb,date,text)', 'v_emp.auth_user_id is not null and v_emp.auth_user_id = auth.uid()', 'p_organization_id'),
    ('wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)', 'v_login is not null and v_login = auth.uid()', 'v_org'),
    ('wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)', 'v_login is not null and v_login = auth.uid()', 'v_org'),
    ('wfo.fn_benefit_enrollment_save(uuid,uuid,jsonb)', 'v_login is not null and v_login = auth.uid()', 'v_org'),
    ('wfo.fn_set_employee_legal_entity(uuid,uuid)', 'v_login is not null and v_login = auth.uid()', 'v_org')
  ) v (sig, guard, org) loop
    v_def := pg_get_functiondef(to_regprocedure(r.sig));
    execute replace(v_def, r.guard, r.guard || ' and not wfo.fn_caller_is_org_admin(' || r.org || ')');
  end loop;
end $patch$;

do $postcheck$
declare r record;
begin
  for r in select c.name from wfo.c69_backup c loop
    if (select prosrc from pg_proc where oid = to_regprocedure(r.name)) not like '%not wfo.fn_caller_is_org_admin(%' then
      raise exception 'ORGSELF_POSTCHECK: % was not patched. Rolling back.', r.name;
    end if;
  end loop;
  if has_function_privilege('authenticated', 'wfo.fn_caller_is_org_admin(bigint)', 'execute') or has_function_privilege('anon', 'wfo.fn_caller_is_org_admin(bigint)', 'execute') then
    raise exception 'ORGSELF_POSTCHECK: the helper is callable by users. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112281000', 'org_admin_self_edit');
commit;
