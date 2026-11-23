-- 20261106130000 — At most 8 hours in total per day on timesheets, enforced by the database (DEF-03). PROPOSED, NOT APPLIED.
--
-- Owner decision (2026-11-06): 8 hours in total per day, across every row (project and internal). The screen blocks Save and
-- Submit over 8 (commit 6967ac4); this makes the rule hold for every writer -- My Timesheet (fn_save_my_timesheet ->
-- fn_replace_timesheet_entries), HR overrides, and any future path.
--
-- HOW: a CONSTRAINT trigger on wfo.wfo_timesheet_entry, AFTER INSERT OR UPDATE OF hours / work_date / employee_id, DEFERRABLE
-- INITIALLY DEFERRED. It runs at the end of the transaction, after the save function has deleted and re-inserted the whole
-- week, so an edit that moves hours between rows of the same day is judged on the final total, not on a half-written week.
-- It sums wfo_timesheet_entry.hours per (organization_id, employee_id, work_date) across all of that person's timesheets.
-- The save functions are NOT replaced (their live bodies stay exactly as they are).
--
-- EXISTING DATA: days already over 8 are not changed and do not block anything until a row on that day is inserted or
-- edited; the preflight lists how many there are (NOTICE) so they can be reviewed. Deleting rows is never blocked.
-- Rollback: rollbacks/20261106130000_..._rollback.sql.  Verify: 20261106130000_..._VERIFY.sql.  Test: tests/timesheet_daily_limit_pglite.mjs.

begin;

do $pre$
declare v_over int;
begin
  if to_regclass('wfo.wfo_timesheet_entry') is null then
    raise exception 'TIMESHEET_LIMIT_DRIFT: wfo.wfo_timesheet_entry is missing. Nothing was changed.';
  end if;
  if (select count(*) from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_timesheet_entry'
        and column_name in ('organization_id', 'employee_id', 'work_date', 'hours')) <> 4 then
    raise exception 'TIMESHEET_LIMIT_DRIFT: wfo_timesheet_entry no longer has organization_id / employee_id / work_date / hours. Nothing was changed.';
  end if;
  if exists (select 1 from pg_trigger where tgrelid = 'wfo.wfo_timesheet_entry'::regclass and tgname = 'trg_wfo_timesheet_daily_limit') then
    raise exception 'TIMESHEET_LIMIT_ALREADY_APPLIED: trg_wfo_timesheet_daily_limit exists. Nothing was changed.';
  end if;
  select count(*) into v_over from (
    select 1 from wfo.wfo_timesheet_entry group by organization_id, employee_id, work_date having sum(coalesce(hours, 0)) > 8
  ) d;
  raise notice 'Existing person-days already over 8 hours: % (left unchanged; they are checked again only when edited).', v_over;
end $pre$;

create or replace function wfo.fn_wfo_timesheet_daily_limit()
returns trigger
language plpgsql
security definer
set search_path = wfo, pg_temp
as $$
declare
  v_total numeric;
  c_max constant numeric := 8;
begin
  if new.work_date is null or new.employee_id is null then return null; end if;
  select coalesce(sum(coalesce(t.hours, 0)), 0) into v_total
    from wfo.wfo_timesheet_entry t
   where t.organization_id = new.organization_id and t.employee_id = new.employee_id and t.work_date = new.work_date;
  if v_total > c_max then
    raise exception 'A day can have at most % hours across all rows. % has % hours.', c_max, to_char(new.work_date, 'Dy DD Mon YYYY'), trim(to_char(v_total, 'FM999990.00'))
      using errcode = '23514', hint = 'timesheet_daily_limit';
  end if;
  return null;
end;
$$;
revoke all on function wfo.fn_wfo_timesheet_daily_limit() from public, anon, authenticated;

create constraint trigger trg_wfo_timesheet_daily_limit
  after insert or update of hours, work_date, employee_id on wfo.wfo_timesheet_entry
  deferrable initially deferred
  for each row execute function wfo.fn_wfo_timesheet_daily_limit();

do $post$
begin
  if not exists (select 1 from pg_trigger where tgrelid = 'wfo.wfo_timesheet_entry'::regclass and tgname = 'trg_wfo_timesheet_daily_limit'
                   and tgdeferrable and tginitdeferred and tgenabled <> 'D') then
    raise exception 'TIMESHEET_LIMIT_POSTCHECK: the deferred daily-limit trigger is missing or not deferred. Rolled back.';
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_wfo_timesheet_daily_limit()', 'EXECUTE') or has_function_privilege('anon', 'wfo.fn_wfo_timesheet_daily_limit()', 'EXECUTE') then
    raise exception 'TIMESHEET_LIMIT_POSTCHECK: the trigger function is callable by a client role. Rolled back.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;
