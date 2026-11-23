-- ROLLBACK for file 67 (timesheet_absence_rules, ledger 20261112279000). PROPOSED, NOT APPLIED. Restores file 61's three functions from wfo.c67_backup. Refuses if one of them is not the body file 67 installed.
begin;
do $preflight$ begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112279000') then raise exception 'TSABS_ROLLBACK_DRIFT: ledger row 20261112279000 is not there. Nothing was changed.'; end if;
  if to_regclass('wfo.c67_backup') is null or (select count(*) from wfo.c67_backup) <> 3 then raise exception 'TSABS_ROLLBACK_DRIFT: the saved definitions are missing. Nothing was changed.'; end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb)')) is distinct from '83c135fd614709aa1ef8f55d9c0b580a' then raise exception 'TSABS_ROLLBACK_DRIFT: wfo.fn_replace_timesheet_entries(uuid,jsonb) is not the body file 67 installed. Nothing was changed.'; end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_submit_my_timesheet(date)')) is distinct from '480681957084fac02cb03a993972650e' then raise exception 'TSABS_ROLLBACK_DRIFT: wfo.fn_submit_my_timesheet(date) is not the body file 67 installed. Nothing was changed.'; end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_my_timesheet(date)')) is distinct from '33f9388d99bef2e79c841d967639976d' then raise exception 'TSABS_ROLLBACK_DRIFT: wfo.fn_my_timesheet(date) is not the body file 67 installed. Nothing was changed.'; end if;
end $preflight$;
do $restore$ declare r record; begin for r in select def from wfo.c67_backup loop execute r.def; end loop; end $restore$;
drop table wfo.c67_backup;
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261112279000';
commit;
