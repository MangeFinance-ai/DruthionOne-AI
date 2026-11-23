-- ROLLBACK for file 80 (wfo_rpt_compliance, ledger 20261112292000). PROPOSED, NOT APPLIED. Drops the two functions and the ledger row. Deploy the app without the Compliance report (and file 81's dashboard, which calls the core) first, or they show an error.
begin;
do $preflight$ begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112292000') then raise exception 'RPT_CMP_ROLLBACK_DRIFT: ledger row 20261112292000 is not there; file 80 is not applied. Nothing was changed.'; end if;
  if exists (select 1 from pg_proc p where p.prosrc ilike '%fn_rpt_compliance_core%' and p.proname not in ('fn_rpt_compliance', 'fn_rpt_compliance_core')) then
    raise exception 'RPT_CMP_ROLLBACK_DRIFT: another function (the dashboard, file 81) calls wfo.fn_rpt_compliance_core; roll file 81 back first. Nothing was changed.'; end if;
end $preflight$;
drop function wfo.fn_rpt_compliance(jsonb);
drop function wfo.fn_rpt_compliance_core(bigint, text, uuid, jsonb);
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261112292000';
commit;
