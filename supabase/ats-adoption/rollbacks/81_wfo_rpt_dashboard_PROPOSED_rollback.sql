-- ROLLBACK for file 81 (wfo_rpt_dashboard, ledger 20261112293000). PROPOSED, NOT APPLIED. Drops the dashboard function and its internal KPI helper and removes the ledger row. Nothing else changes.
begin;
do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112293000') then raise exception 'RPTDASH_ROLLBACK_DRIFT: ledger row 20261112293000 is not there; file 81 is not applied. Nothing was changed.'; end if;
end $preflight$;
drop function if exists wfo.fn_rpt_dashboard(jsonb);
drop function if exists wfo.fn_rpt_kpi_pick(jsonb, text, text, text);
delete from supabase_migrations.schema_migrations where version = '20261112293000';
notify pgrst, 'reload schema';
commit;
