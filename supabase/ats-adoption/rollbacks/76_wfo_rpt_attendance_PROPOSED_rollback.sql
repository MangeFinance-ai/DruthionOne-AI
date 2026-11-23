-- ROLLBACK for file 76_wfo_rpt_attendance (wfo_rpt_attendance, ledger 20261112288000). PROPOSED, NOT APPLIED. Drops the functions the file created and its ledger row. Roll back file 81 (dashboard) first if it is applied: it calls the core and plpgsql does not track that.
begin;
do $preflight$ begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112288000') then raise exception 'RPT_ROLLBACK_DRIFT: ledger row 20261112288000 is not there; file 76_wfo_rpt_attendance is not applied. Nothing was changed.'; end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112293000') then raise exception 'RPT_ROLLBACK_DRIFT: file 81 (dashboard, ledger 20261112293000) is applied and calls this report; roll it back first. Nothing was changed.'; end if;
end $preflight$;
drop function wfo.fn_rpt_attendance(jsonb);
drop function wfo.fn_rpt_attendance_core(bigint, text, uuid, jsonb);
drop function wfo.fn_rpt_att_agg(bigint, text, uuid, jsonb, date, date);
drop function wfo.fn_rpt_att_per(bigint, text, uuid, jsonb, date, date);
drop function wfo.fn_rpt_working_days(bigint, uuid, date, date);
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261112288000';
commit;
