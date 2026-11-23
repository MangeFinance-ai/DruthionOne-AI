-- Rollback for 20b: restores fn_delete_organization_cascade to its 2026-10-30 live definition (md5 checked).
begin;
do $restore$
declare
  v_def text;
  v_anchor text := '  delete from wfo.wfo_employee_address        where organization_id = any(v_org_ids);';
  v_added text;
begin
  v_added := E'  -- Payroll (20261030201000): children before parents, before the employees they reference.\n'
        || E'  delete from wfo.wfo_payroll_download_log     where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payslip_earning          where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payslip_deduction        where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payslip                  where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payroll_run              where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payroll_component_config where organization_id = any(v_org_ids);\n'
        || v_anchor;
  v_def := replace(pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure), v_added, v_anchor);
  execute v_def;
  if md5(pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) <> 'e7c832dd8d10eb10b42b5145f20f96cb' then
    raise exception 'PAYROLL_CASCADE_ROLLBACK: the restored function does not match the snapshot.';
  end if;
end $restore$;
delete from supabase_migrations.schema_migrations where version = '20261030201000';
notify pgrst, 'reload schema';
commit;
