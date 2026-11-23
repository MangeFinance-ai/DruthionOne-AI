-- ROLLBACK for file 61 (ledger 20261112272000). PROPOSED, NOT APPLIED.
-- Restores the five replaced functions from wfo.c61_backup (the definitions saved when file 61 was applied; their md5s were f59b39a20c7adcbef8f186532b818a8e, 410e7abed2bdecb67c1eaeeab445a2a4, d6822816cb0dd53466001ec552caf82e, 925816b0b38ff4e2cc36bbab8465592c, 20055baa5df1b610bfc800a63eaaa097) and the old ledger check, then drops everything file 61 added.
-- REFUSES, changing nothing, when (a) any ledger row came from a timesheet, (b) any timesheet entry names a leave type, (c) any leave flag exists, (d) a replaced function is no longer the body file 61 installed, or
-- (e) the backup table is missing. (a) to (c) are history: export or remove them on purpose first. A week reopened or an approval done under file 61 stays as it is.
begin;

do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112272000') then
    raise exception 'TS_ROLLBACK_DRIFT: ledger row 20261112272000 is not there; file 61 is not applied. Nothing was changed.';
  end if;
  if to_regclass('wfo.c61_backup') is null then
    raise exception 'TS_ROLLBACK_DRIFT: wfo.c61_backup is missing, so the old definitions cannot be restored. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_timesheet_guard()')) is distinct from '64a2c01aee833d4714e6fe69cf48af97' then
    raise exception 'TS_ROLLBACK_DRIFT: wfo.fn_wfo_timesheet_guard() is not the body file 61 installed. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb)')) is distinct from 'df9011d4a7ae447bb9c4523e35c4e16e' then
    raise exception 'TS_ROLLBACK_DRIFT: wfo.fn_replace_timesheet_entries(uuid,jsonb) is not the body file 61 installed. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_submit_my_timesheet(date)')) is distinct from '1c5d81f00d01a8a0622115a87b6277cf' then
    raise exception 'TS_ROLLBACK_DRIFT: wfo.fn_submit_my_timesheet(date) is not the body file 61 installed. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_decide_leave_request(uuid,text,integer,text)')) is distinct from '6ef295f79b644ce776d54dea0a9845e7' then
    raise exception 'TS_ROLLBACK_DRIFT: wfo.fn_decide_leave_request(uuid,text,integer,text) is not the body file 61 installed. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_my_timesheet(date)')) is distinct from 'ad14e2884b88450eb8479019489ce4b7' then
    raise exception 'TS_ROLLBACK_DRIFT: wfo.fn_my_timesheet(date) is not the body file 61 installed. Nothing was changed.';
  end if;
  if exists (select 1 from wfo.wfo_leave_ledger where timesheet_id is not null) then
    raise exception 'TS_ROLLBACK_DATA: leave ledger rows written from timesheets exist. Nothing was changed.';
  end if;
  if exists (select 1 from wfo.wfo_timesheet_entry where leave_type_id is not null) then
    raise exception 'TS_ROLLBACK_DATA: timesheet entries that name a leave type exist. Nothing was changed.';
  end if;
  if exists (select 1 from wfo.wfo_timesheet_leave_flag) then
    raise exception 'TS_ROLLBACK_DATA: timesheet leave flags exist. Nothing was changed.';
  end if;
end $preflight$;

drop trigger trg_wfo_timesheet_leave_usage on wfo.wfo_timesheet;
drop function wfo.fn_wfo_timesheet_leave_usage();
drop function wfo.fn_reopen_my_timesheet(date);
drop function wfo.fn_hr_reopen_timesheet(uuid);
drop function wfo.fn_timesheet_autofill_leave(uuid);

-- the old definitions go back first, so nothing refers to the helpers any more
do $restore$
declare r record;
begin
  for r in select def from wfo.c61_backup where kind = 'function' loop execute r.def; end loop;
end $restore$;

drop function wfo.fn_timesheet_leave_shortfall(uuid);
drop function wfo.fn_timesheet_leave_days(uuid);
drop function wfo.fn_timesheet_pay_period_locked(bigint, date);
drop function wfo.fn_timesheet_in_reopen_window(bigint, date, date);
drop function wfo.fn_timesheet_days_text(numeric);
drop function wfo.fn_timesheet_leave_day_hours(bigint);
drop table wfo.wfo_timesheet_leave_flag;

alter table wfo.wfo_leave_ledger drop constraint wfo_leave_ledger_reversal_chk, drop constraint wfo_leave_ledger_timesheet_day_chk, drop constraint wfo_leave_ledger_usage_source_chk;
drop index wfo.ux_wfo_leave_ledger_reversal;
drop index wfo.ix_wfo_leave_ledger_timesheet;
alter table wfo.wfo_leave_ledger drop column reverses_ledger_entry_id, drop column usage_date, drop column timesheet_id;
do $oldcheck$
declare r record;
begin
  select name, def into r from wfo.c61_backup where kind = 'constraint';
  execute format('alter table wfo.wfo_leave_ledger add constraint %I %s', r.name, r.def);
end $oldcheck$;
drop index wfo.ix_wfo_timesheet_entry_leave_request;
alter table wfo.wfo_timesheet_entry drop constraint wfo_timesheet_entry_leave_request_chk;
alter table wfo.wfo_timesheet_entry drop column leave_request_id;
alter table wfo.wfo_timesheet_entry drop constraint wfo_timesheet_entry_leave_type_chk;
alter table wfo.wfo_timesheet_entry drop column leave_type_id;
drop table wfo.c61_backup;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112272000';

commit;
