-- PROPOSED -- NOT APPLIED. Payroll build, file 28: organization deletion learns about the employee bank-account and tax-profile tables.
-- Records itself in supabase_migrations.schema_migrations as 20261102110000 (name payroll_people_cascade).
-- MUST FOLLOW: file 27 (creates the tables) and file 20b (payroll_cascade, ledger 20261030201000), whose result this file patches.
--
-- admin.fn_delete_organization_cascade(bigint,text,text) deletes wfo_employee rows; wfo_employee_bank_account and wfo_employee_tax_profile reference wfo_employee, so an organization
-- with either would fail with a raw 23503. This file adds two delete lines, immediately before the payroll block that file 20b added (which itself sits before the employee tables):
--   wfo_employee_bank_account, wfo_employee_tax_profile.
-- One text replacement of the live definition behind an md5 drift guard (PEOPLE_CASCADE_DRIFT); nothing else changes.
--
-- DRIFT GUARD VALUE: e6ff9fc3587842252331fb4eec5b0fb8 is the md5 of pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)') live on 2 Nov 2026, i.e. after file 20b.
-- The reviewer re-reads it just before applying (select md5(pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure));) and edits the constant below
-- if ANY cascade file has been applied since. Never reuse an older value.

begin;

do $preflight$
declare
  v_def text;
begin
  if to_regclass('wfo.wfo_employee_bank_account') is null or to_regclass('wfo.wfo_employee_tax_profile') is null then
    raise exception 'PEOPLE_CASCADE_DRIFT: the new tables are missing (apply file 27 first).';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261030201000') then
    raise exception 'PEOPLE_CASCADE_DRIFT: ledger row 20261030201000 (file 20b) is missing; this file must follow it.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102110000') then
    raise exception 'PEOPLE_CASCADE_DRIFT: ledger row 20261102110000 already exists; this file is already applied.';
  end if;
  v_def := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  if md5(v_def) <> 'e6ff9fc3587842252331fb4eec5b0fb8' then
    raise exception 'PEOPLE_CASCADE_DRIFT: fn_delete_organization_cascade changed since the 2 Nov 2026 read (md5 %). Re-read it and update the guard value.', md5(v_def);
  end if;
end $preflight$;

do $patch$
declare
  v_def   text;
  v_old   text := E'  -- Payroll (20261030201000): children before parents, before the employees they reference.\n';
  v_new   text;
  v_count integer;
begin
  v_new := E'  -- People pay data (20261102110000): bank accounts and tax profiles reference the employees deleted below.\n'
        || E'  delete from wfo.wfo_employee_bank_account     where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_employee_tax_profile      where organization_id = any(v_org_ids);\n'
        || v_old;
  v_def := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_count <> 1 then
    raise exception 'PEOPLE_CASCADE_DRIFT: expected one anchor line (the payroll block comment) in fn_delete_organization_cascade, found %.', v_count;
  end if;
  execute replace(v_def, v_old, v_new);
end $patch$;

do $postcheck$
declare v_def text := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
begin
  if position('wfo.wfo_employee_bank_account' in v_def) = 0 or position('wfo.wfo_employee_tax_profile' in v_def) = 0 then
    raise exception 'PEOPLE_CASCADE_DRIFT: postcheck failed, the cascade was not patched.';
  end if;
  -- they must be deleted before the employees: first position of each new delete is before the first delete of wfo_employee
  if position('delete from wfo.wfo_employee_bank_account' in v_def) > position('delete from wfo.wfo_employee ' in v_def) and position('delete from wfo.wfo_employee ' in v_def) > 0 then
    raise exception 'PEOPLE_CASCADE_DRIFT: postcheck failed, the new deletes come after the employee delete.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102110000', 'payroll_people_cascade');

commit;
