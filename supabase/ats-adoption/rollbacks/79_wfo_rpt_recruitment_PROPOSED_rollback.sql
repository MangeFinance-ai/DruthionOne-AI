-- ROLLBACK for file 79 (wfo_rpt_recruitment, ledger 20261112291000). PROPOSED, NOT APPLIED. Drops the four functions and the ledger row. Deploy the app without the Recruitment report (and file 81's dashboard, which calls the core) first, or they show an error.
begin;
do $preflight$ begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112291000') then raise exception 'RPT_REC_ROLLBACK_DRIFT: ledger row 20261112291000 is not there; file 79 is not applied. Nothing was changed.'; end if;
  if exists (select 1 from pg_proc p where p.prosrc ilike '%fn_rpt_recruitment_core%' and p.proname not in ('fn_rpt_recruitment', 'fn_rpt_recruitment_core')) then
    raise exception 'RPT_REC_ROLLBACK_DRIFT: another function (the dashboard, file 81) calls wfo.fn_rpt_recruitment_core; roll file 81 back first. Nothing was changed.'; end if;
end $preflight$;
drop function wfo.fn_rpt_recruitment(jsonb);
drop function wfo.fn_rpt_recruitment_core(bigint, text, uuid, jsonb);
drop function wfo.fn_rpt_rec_apps(bigint, text, uuid, jsonb, date, date);
drop function wfo.fn_rpt_rec_openings(bigint, text, uuid, jsonb);
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261112291000';
commit;
