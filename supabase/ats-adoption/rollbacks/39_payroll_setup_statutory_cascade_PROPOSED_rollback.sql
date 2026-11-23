-- Rollback for file 39: removes the four delete lines and checks the result is the exact definition the file started from (md5 4f445e2b218d71911c4e50ccfa406f38).
-- If another cascade file was applied after 39, this check fails and nothing is changed: restore by hand from that file's own rollback chain.
-- Run this BEFORE the rollbacks of files 36 and 38.
begin;
do $restore$
declare
  v_def text := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  v_added text := E'  -- Payroll setup and statutory (20261102210000): payments and filings before the authorities they name; all before the payroll runs and employees.\n'
        || E'  delete from wfo.wfo_payroll_statutory_payment  where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payroll_statutory_filing   where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payroll_authority          where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_payroll_calendar           where organization_id = any(v_org_ids);\n';
begin
  if position(v_added in v_def) = 0 then
    raise exception 'SETUP_STATUTORY_CASCADE_ROLLBACK: the added lines are not in the function (file 39 not applied, or the function changed since).';
  end if;
  execute replace(v_def, v_added, '');
  if md5(pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) <> '4f445e2b218d71911c4e50ccfa406f38' then
    raise exception 'SETUP_STATUTORY_CASCADE_ROLLBACK: the restored function does not match the definition file 39 started from.';
  end if;
end $restore$;
delete from supabase_migrations.schema_migrations where version = '20261102210000';
notify pgrst, 'reload schema';
commit;
