-- ROLLBACK for file 75_wfo_rpt_attrition (wfo_rpt_attrition, ledger 20261112287000). PROPOSED, NOT APPLIED. Drops the functions the file created and its ledger row. Roll back file 81 (dashboard) first if it is applied: it calls the core and plpgsql does not track that.
begin;
do $preflight$ begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112287000') then raise exception 'RPT_ROLLBACK_DRIFT: ledger row 20261112287000 is not there; file 75_wfo_rpt_attrition is not applied. Nothing was changed.'; end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112293000') then raise exception 'RPT_ROLLBACK_DRIFT: file 81 (dashboard, ledger 20261112293000) is applied and calls this report; roll it back first. Nothing was changed.'; end if;
end $preflight$;
drop function wfo.fn_rpt_attrition(jsonb);
drop function wfo.fn_rpt_attrition_core(bigint, text, uuid, jsonb);
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261112287000';
commit;
