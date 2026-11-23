-- SQL behaviour tests for wfo.fn_my_timesheet_weeks (20261022180000).
-- NOT RUN: this checkout has no local PostgreSQL / Docker database. Never run against Supabase.
--
-- Prerequisites (disposable local database only): the identities and admin.test_grant stand-in from tests/00_fixture.sql
-- (U1 Eve = E1, U2 Mia = E2, organization 1), admin.organization with time_zone, wfo_employee.hire_date, the live
-- timesheet tables and triggers, and 20261022180000 applied. Weeks are chosen relative to today so the file holds
-- on any day.
\set ON_ERROR_STOP on
begin;

create function pg_temp.fails(p_sql text, p_errcode text) returns boolean language plpgsql as $$
begin execute p_sql; return false;
exception when others then if sqlstate <> p_errcode then raise exception 'expected % got % (%)', p_errcode, sqlstate, sqlerrm; end if; return true; end $$;

do $t$
declare
  v_today date := (now() at time zone 'Asia/Kolkata')::date;
  v_this  date := date_trunc('week', v_today)::date;
  v_ts    uuid;
  r       record;
begin
  update admin.organization set time_zone = null where organization_id = 1;
  update wfo.wfo_employee set hire_date = v_this - 70 where employee_id = 'e0000000-0000-0000-0000-000000000001';

  -- E1: an approved week three weeks ago with billable and non-billable entries; nothing two weeks ago.
  insert into wfo.wfo_timesheet (organization_id, employee_id, week_start, status) values (1, 'e0000000-0000-0000-0000-000000000001', v_this - 21, 'draft') returning timesheet_id into v_ts;
  insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, project_id, work_date, hours, description, is_billable)
  values (v_ts, 1, 'e0000000-0000-0000-0000-000000000001', null, v_this - 21, 6, 'Billable', true),
         (v_ts, 1, 'e0000000-0000-0000-0000-000000000001', null, v_this - 20, 2, 'Admin', false);
  update wfo.wfo_timesheet set status = 'submitted' where timesheet_id = v_ts;
  -- E2's sheet in the same week must never appear for E1.
  insert into wfo.wfo_timesheet (organization_id, employee_id, week_start, status) values (1, 'e0000000-0000-0000-0000-000000000002', v_this - 14, 'draft');

  perform set_config('test.uid', '00000000-0000-0000-0000-000000000001', true);
  perform set_config('test.org', '1', true);
  set local role authenticated;

  -- 1. One row per week, newest first, weeks before hire omitted (hire = 10 weeks ago -> 11 weeks back to v_this - 70).
  if (select count(*) from wfo.fn_my_timesheet_weeks(v_this - 140, v_this)) <> 11 then raise exception 'FAIL hire-date cut'; end if;
  if (select array_agg(week_start) from (select week_start from wfo.fn_my_timesheet_weeks(v_this - 14, v_this)) x) <> array[v_this, v_this - 7, v_this - 14] then
    raise exception 'FAIL order or week starts';
  end if;
  -- Any day inside a week normalises to its Monday.
  if (select min(week_start) from wfo.fn_my_timesheet_weeks(v_this - 12, v_this + 2)) <> v_this - 14 then raise exception 'FAIL Monday normalisation'; end if;

  -- 2. Stored status and the billable split.
  select * into r from wfo.fn_my_timesheet_weeks(v_this - 21, v_this - 21);
  if r.status <> 'submitted' or r.billable_hours <> 6 or r.non_billable_hours <> 2 or r.total_hours <> 8 or r.week_end <> v_this - 15 or r.submitted_at is null then
    raise exception 'FAIL stored week %', row_to_json(r);
  end if;

  -- 3. A past week with no timesheet is missing (E2's sheet is not E1's); a week whose Friday has not come is not_started.
  if (select status from wfo.fn_my_timesheet_weeks(v_this - 14, v_this - 14)) <> 'missing' then raise exception 'FAIL missing'; end if;
  if (select status from wfo.fn_my_timesheet_weeks(v_this + 7, v_this + 7)) <> 'not_started' then raise exception 'FAIL not_started'; end if;
  if v_today >= v_this + 4 then
    if (select status from wfo.fn_my_timesheet_weeks(v_this, v_this)) <> 'missing' then raise exception 'FAIL current week after Friday'; end if;
  elsif (select status from wfo.fn_my_timesheet_weeks(v_this, v_this)) <> 'not_started' then raise exception 'FAIL current week before Friday'; end if;

  -- 4. Range limits.
  if not pg_temp.fails(format('select * from wfo.fn_my_timesheet_weeks(%L, %L)', v_this - 26 * 7, v_this), '22023') then raise exception 'FAIL 27 weeks allowed'; end if;
  if (select count(*) from wfo.fn_my_timesheet_weeks(v_this - 25 * 7, v_this)) > 26 then raise exception 'FAIL 26-week cap'; end if;
  if not pg_temp.fails(format('select * from wfo.fn_my_timesheet_weeks(%L, %L)', v_this, v_this - 7), '22023') then raise exception 'FAIL reversed range'; end if;
  reset role;

  -- 5. Without WFO_MY_TIMESHEET READ the call is refused; anon cannot execute.
  delete from admin.test_grant where auth_uid = '00000000-0000-0000-0000-000000000001' and code = 'WFO_MY_TIMESHEET' and privilege = 'READ';
  set local role authenticated;
  if not pg_temp.fails(format('select * from wfo.fn_my_timesheet_weeks(%L, %L)', v_this, v_this), '42501') then raise exception 'FAIL caller without READ'; end if;
  reset role;
  set local role anon;
  if not pg_temp.fails(format('select * from wfo.fn_my_timesheet_weeks(%L, %L)', v_this, v_this), '42501') then raise exception 'FAIL anon executed'; end if;
  reset role;
  raise notice 'ALL MY TIMESHEET WEEKS ASSERTIONS PASSED';
end $t$;
rollback;
