-- PROPOSED -- NOT APPLIED. Payroll build, file 20b: organization deletion learns about payroll data.
--
-- admin.fn_delete_organization_cascade(bigint,text,text) (live, snapshot live-snapshots/fn_delete_organization_cascade.live.sql,
-- md5 e7c832dd8d10eb10b42b5145f20f96cb) deletes the wfo employee tables but never touches the payroll tables, so an organization
-- with payroll rows would fail with a raw 23503 on wfo_employee (wfo_payslip.employee_id has no ON DELETE action). This file adds,
-- immediately before the first wfo delete, in dependency order:
--   wfo_payroll_download_log (file 20; also ON DELETE CASCADE from the organization, listed first as the brief requires),
--   wfo_payslip_earning, wfo_payslip_deduction, wfo_payslip, wfo_payroll_run, wfo_payroll_component_config.
-- The patch is one text replacement of the live definition behind an md5 drift guard (PAYROLL_CASCADE_DRIFT); nothing else changes.
--
-- ⚠️ wfo.check_payslip_lock() (not read by this build) blocks writes to payslip LINES once the payslip is published. If it also
--    blocks the DELETE, deleting an organization that holds PUBLISHED payslips still fails, now with the lock's own message instead
--    of a foreign-key error. That is the existing immutability rule, not changed here; read the function before deleting such an org.
--
-- Needs file 20 applied. Records itself in supabase_migrations.schema_migrations as 20261030201000.

begin;

do $preflight$
declare
  v_def text;
begin
  if to_regclass('wfo.wfo_payroll_download_log') is null then
    raise exception 'PAYROLL_CASCADE_DRIFT: wfo.wfo_payroll_download_log is missing (apply file 20 first).';
  end if;
  v_def := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  if md5(v_def) <> 'e7c832dd8d10eb10b42b5145f20f96cb' then
    raise exception 'PAYROLL_CASCADE_DRIFT: fn_delete_organization_cascade changed since the 2026-10-30 snapshot (md5 %).', md5(v_def);
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261030201000') then
    raise exception 'PAYROLL_CASCADE_DRIFT: ledger row 20261030201000 already exists.';
  end if;
end $preflight$;

do $patch$
declare
  v_def   text;
  v_old   text := '  delete from wfo.wfo_employee_address        where organization_id = any(v_org_ids);';
  v_new   text;
  v_count integer;
begin
  v_new := E'  -- Payroll (20261030201000): children before parents, before the employees they reference.\n'
        || E'  delete from wfo.wfo_payroll_download_log     where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payslip_earning          where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payslip_deduction        where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payslip                  where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payroll_run              where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payroll_component_config where organization_id = any(v_org_ids);\n'
        || v_old;
  v_def := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_count <> 1 then
    raise exception 'PAYROLL_CASCADE_DRIFT: expected one anchor line in fn_delete_organization_cascade, found %.', v_count;
  end if;
  execute replace(v_def, v_old, v_new);
end $patch$;

do $postcheck$
begin
  if position('wfo.wfo_payroll_download_log' in pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) = 0 then
    raise exception 'PAYROLL_CASCADE_DRIFT: postcheck failed, the cascade was not patched.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261030201000', 'payroll_cascade');

commit;
