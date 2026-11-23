-- ROLLBACK for file 78 (wfo_rpt_diversity, ledger 20261112290000). PROPOSED, NOT APPLIED. Drops the four functions and the ledger row. Deploy the app without the Diversity report (and file 81's dashboard, which calls the core) first, or they show an error.
begin;
do $preflight$ begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112290000') then raise exception 'RPT_DIV_ROLLBACK_DRIFT: ledger row 20261112290000 is not there; file 78 is not applied. Nothing was changed.'; end if;
  if exists (select 1 from pg_proc p where p.prosrc ilike '%fn_rpt_diversity_core%' and p.proname not in ('fn_rpt_diversity', 'fn_rpt_diversity_core')) then
    raise exception 'RPT_DIV_ROLLBACK_DRIFT: another function (the dashboard, file 81) calls wfo.fn_rpt_diversity_core; roll file 81 back first. Nothing was changed.'; end if;
end $preflight$;
drop function wfo.fn_rpt_diversity(jsonb);
drop function wfo.fn_rpt_diversity_core(bigint, text, uuid, jsonb);
drop function wfo.fn_rpt_div_rows(bigint, text, uuid, jsonb, date);
drop function wfo.fn_rpt_div_chart(text, text, text, text, jsonb, integer, integer, text);
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261112290000';
commit;
