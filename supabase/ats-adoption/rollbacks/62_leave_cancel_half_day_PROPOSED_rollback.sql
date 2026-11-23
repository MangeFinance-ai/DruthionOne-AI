-- ROLLBACK for file 62 (ledger 20261112274000). PROPOSED, NOT APPLIED.
-- Restores the two functions and the two checks from wfo.c62_backup and drops fn_timesheet_unfill_leave. REFUSES, changing nothing, when (a) a half-day request (days 0.5) exists, because the old whole-days check
-- would reject it, (b) a CANCEL_* flag exists, because the old reason check would reject it, (c) a replaced function is not the body file 62 installed, or (d) the backup is missing.
begin;

do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112274000') then
    raise exception 'HALF_ROLLBACK_DRIFT: ledger row 20261112274000 is not there; file 62 is not applied. Nothing was changed.';
  end if;
  if to_regclass('wfo.c62_backup') is null then raise exception 'HALF_ROLLBACK_DRIFT: wfo.c62_backup is missing. Nothing was changed.'; end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_cancel_leave_request(uuid,integer,text)')) is distinct from 'b6f245e80902a685952d624f85737e2b'
     or (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_timesheet_autofill_leave(uuid)')) is distinct from '34178fcc99aae0266461f9066c0e4f1a' then
    raise exception 'HALF_ROLLBACK_DRIFT: a replaced function is not the body file 62 installed. Nothing was changed.';
  end if;
  if exists (select 1 from wfo.wfo_leave_request where days <> trunc(days)) then
    raise exception 'HALF_ROLLBACK_DATA: half-day leave requests exist; the old whole-days check would reject them. Nothing was changed.';
  end if;
  if exists (select 1 from wfo.wfo_timesheet_leave_flag where reason like 'CANCEL%') then
    raise exception 'HALF_ROLLBACK_DATA: cancel flags exist; the old reason check would reject them. Nothing was changed.';
  end if;
end $preflight$;

do $restore$
declare r record;
begin
  for r in select def from wfo.c62_backup where kind = 'function' loop execute r.def; end loop;
end $restore$;
drop function wfo.fn_timesheet_unfill_leave(uuid);
alter table wfo.wfo_leave_request drop constraint wfo_leave_request_days_whole_or_half_chk;
alter table wfo.wfo_timesheet_leave_flag drop constraint wfo_timesheet_leave_flag_reason_chk;
do $oldchecks$
declare r record;
begin
  for r in select name, def, kind from wfo.c62_backup where kind in ('days_check', 'flag_check') loop
    execute format('alter table %s add constraint %I %s', case r.kind when 'days_check' then 'wfo.wfo_leave_request' else 'wfo.wfo_timesheet_leave_flag' end, r.name, r.def);
  end loop;
end $oldchecks$;
drop table wfo.c62_backup;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112274000';

commit;
