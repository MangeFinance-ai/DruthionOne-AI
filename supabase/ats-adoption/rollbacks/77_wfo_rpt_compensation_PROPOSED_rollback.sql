-- ROLLBACK for file 77 (wfo_rpt_compensation, ledger 20261112289000). PROPOSED, NOT APPLIED. Drops the five functions and the ledger row. Deploy the app without the Compensation report (and file 81's dashboard, which calls the core) first, or they show an error.
begin;
do $preflight$ begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112289000') then raise exception 'RPT_COMP_ROLLBACK_DRIFT: ledger row 20261112289000 is not there; file 77 is not applied. Nothing was changed.'; end if;
  if exists (select 1 from pg_proc p where p.prosrc ilike '%fn_rpt_compensation_core%' and p.proname not in ('fn_rpt_compensation', 'fn_rpt_compensation_core')) then
    raise exception 'RPT_COMP_ROLLBACK_DRIFT: another function (the dashboard, file 81) calls wfo.fn_rpt_compensation_core; roll file 81 back first. Nothing was changed.'; end if;
end $preflight$;
drop function wfo.fn_rpt_compensation(jsonb);
drop function wfo.fn_rpt_compensation_core(bigint, text, uuid, jsonb);
drop function wfo.fn_rpt_comp_salary_rows(bigint, text, uuid, jsonb, date);
drop function wfo.fn_rpt_comp_payslip_rows(bigint, text, uuid, jsonb, date, date);
drop function wfo.fn_rpt_comp_group(jsonb, text, integer);
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261112289000';
commit;
