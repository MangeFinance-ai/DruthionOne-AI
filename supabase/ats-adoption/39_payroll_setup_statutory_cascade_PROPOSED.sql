-- PROPOSED -- NOT APPLIED. Payroll build, file 39: organization deletion learns about the pay calendar and the three statutory tables. Apply after 28, 36 and 38.
-- Records itself in supabase_migrations.schema_migrations as 20261102210000 (name payroll_setup_statutory_cascade). Apply BEFORE the app deploy (after 36 and 38).
--
-- admin.fn_delete_organization_cascade(bigint,text,text) deletes payroll runs and employees. wfo_payroll_calendar (file 36) references the organization, and wfo_payroll_authority,
-- wfo_payroll_statutory_payment and wfo_payroll_statutory_filing (file 38) reference the organization, the authority and the payroll RUN, so an organization with any of them would fail with a raw 23503.
-- This file adds four delete lines, immediately before the people-data block that file 28 added (which itself sits before the payroll block and the employee tables), children before parents:
--   wfo_payroll_statutory_payment, wfo_payroll_statutory_filing, wfo_payroll_authority, wfo_payroll_calendar.
-- One text replacement of the live definition behind an md5 drift guard (SETUP_STATUTORY_CASCADE_DRIFT); nothing else changes.
--
-- DRIFT GUARD VALUE: 4f445e2b218d71911c4e50ccfa406f38 is the md5 of pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)') live on 2 Nov 2026 after file 28.
-- The reviewer re-reads it just before applying (select md5(pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure));) and edits the constant below
-- if ANY cascade file has been applied since. Never reuse an older value.

begin;

do $preflight$
declare
  v_def text;
begin
  if to_regclass('wfo.wfo_payroll_calendar') is null then
    raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: wfo.wfo_payroll_calendar is missing (apply file 36 first).';
  end if;
  if to_regclass('wfo.wfo_payroll_authority') is null or to_regclass('wfo.wfo_payroll_statutory_payment') is null or to_regclass('wfo.wfo_payroll_statutory_filing') is null then
    raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: a statutory table is missing (apply file 38 first).';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261102110000') then
    raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: ledger row 20261102110000 (file 28) is missing; this file must follow it.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261102180000') then
    raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: ledger row 20261102180000 (file 36) is missing.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261102200000') then
    raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: ledger row 20261102200000 (file 38) is missing.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102210000') then
    raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: ledger row 20261102210000 already exists; this file is already applied.';
  end if;
  v_def := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  if md5(v_def) <> '4f445e2b218d71911c4e50ccfa406f38' then
    raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: fn_delete_organization_cascade changed since the 2 Nov 2026 read (md5 %). Re-read it and update the guard value.', md5(v_def);
  end if;
end $preflight$;

do $patch$
declare
  v_def   text;
  v_old   text := E'  -- People pay data (20261102110000): bank accounts and tax profiles reference the employees deleted below.\n';
  v_new   text;
  v_count integer;
begin
  v_new := E'  -- Payroll setup and statutory (20261102210000): payments and filings before the authorities they name; all before the payroll runs and employees.\n'
        || E'  delete from wfo.wfo_payroll_statutory_payment  where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payroll_statutory_filing   where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payroll_authority          where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payroll_calendar           where organization_id = any(v_org_ids);\n'
        || v_old;
  v_def := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_count <> 1 then
    raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: expected one anchor line (the people-data block comment) in fn_delete_organization_cascade, found %.', v_count;
  end if;
  execute replace(v_def, v_old, v_new);
end $patch$;

do $postcheck$
declare v_def text := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure); v_t text;
begin
  foreach v_t in array array['wfo.wfo_payroll_statutory_payment', 'wfo.wfo_payroll_statutory_filing', 'wfo.wfo_payroll_authority', 'wfo.wfo_payroll_calendar'] loop
    if position('delete from ' || v_t in v_def) = 0 then raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: postcheck failed, % is not deleted by the cascade.', v_t; end if;
    if position('delete from ' || v_t in v_def) > position('delete from wfo.wfo_employee ' in v_def) and position('delete from wfo.wfo_employee ' in v_def) > 0 then
      raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: postcheck failed, % is deleted after the employees.', v_t;
    end if;
  end loop;
  if position('delete from wfo.wfo_payroll_statutory_payment' in v_def) > position('delete from wfo.wfo_payroll_authority' in v_def)
     or position('delete from wfo.wfo_payroll_statutory_filing' in v_def) > position('delete from wfo.wfo_payroll_authority' in v_def) then
    raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: postcheck failed, an authority is deleted before the payments or filings that name it.';
  end if;
  if position('delete from wfo.wfo_payroll_statutory_payment' in v_def) > position('delete from wfo.wfo_payroll_run' in v_def) and position('delete from wfo.wfo_payroll_run' in v_def) > 0 then
    raise exception 'SETUP_STATUTORY_CASCADE_DRIFT: postcheck failed, payments are deleted after the payroll runs they name.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102210000', 'payroll_setup_statutory_cascade');

commit;
