-- SQL behaviour tests for wfo.fn_my_holidays (20261022170000).
-- NOT RUN: this checkout has no local PostgreSQL / Docker database. Never run against Supabase.
--
-- Prerequisites (disposable local database only): the identities and admin.test_grant stand-in from
-- tests/00_fixture.sql (U1 Eve = E1 in organization 1, U4 Xia in organization 2), admin.country,
-- admin.organization_location, wfo_holiday_calendar / wfo_holiday with the live shape, and 20261022170000 applied.
\set ON_ERROR_STOP on
begin;

insert into admin.country (country_id, country_name) values (91, 'India'), (1, 'United States') on conflict do nothing;
insert into admin.organization_location (id, organization_id, country_id) values ('a0000000-0000-0000-0000-000000000091', 1, 91) on conflict do nothing;
update wfo.wfo_employee set work_location_id = 'a0000000-0000-0000-0000-000000000091' where employee_id = 'e0000000-0000-0000-0000-000000000001';
insert into wfo.wfo_holiday_calendar (holiday_calendar_id, organization_id, country_id, weekend_days, is_active) values
  ('c0000000-0000-0000-0000-000000000001', 1, null, '{6,7}', true),
  ('c0000000-0000-0000-0000-000000000091', 1, 91,   '{6,7}', true),
  ('c0000000-0000-0000-0000-000000000099', 1, 1,    '{6,7}', false),
  ('c0000000-0000-0000-0000-000000000200', 2, null, '{6,7}', true);
insert into wfo.wfo_holiday (organization_id, holiday_calendar_id, holiday_date, holiday_name, is_optional, is_active) values
  (1, 'c0000000-0000-0000-0000-000000000091', '2026-01-26', 'Republic Day', false, true),
  (1, 'c0000000-0000-0000-0000-000000000091', '2026-11-08', 'Diwali', false, true),
  (1, 'c0000000-0000-0000-0000-000000000091', '2026-03-03', 'Holika Dahan', true, true),
  (1, 'c0000000-0000-0000-0000-000000000091', '2026-05-01', 'Inactive day', false, false),
  (1, 'c0000000-0000-0000-0000-000000000091', '2027-01-26', 'Republic Day', false, true),
  (1, 'c0000000-0000-0000-0000-000000000001', '2026-12-25', 'Christmas Day', false, true);
insert into admin.test_grant values ('00000000-0000-0000-0000-000000000001', 1, 'WFO_MY_LEAVE', 'READ');

create function pg_temp.fails(p_sql text, p_errcode text) returns boolean language plpgsql as $$
begin execute p_sql; return false;
exception when others then if sqlstate <> p_errcode then raise exception 'expected % got % (%)', p_errcode, sqlstate, sqlerrm; end if; return true; end $$;

do $t$
declare v jsonb;
begin
  perform set_config('test.uid', '00000000-0000-0000-0000-000000000001', true);
  perform set_config('test.org', '1', true);
  set local role authenticated;

  -- 1. Default = the work-location country's calendar; only its ACTIVE holidays in the year.
  v := wfo.fn_my_holidays(2026);
  if v->'calendar'->>'name' <> 'India' then raise exception 'FAIL default calendar %', v->'calendar'; end if;
  if (select array_agg(x->>'holiday_date' order by x->>'holiday_date') from jsonb_array_elements(v->'holidays') x) <> array['2026-01-26','2026-03-03','2026-11-08'] then
    raise exception 'FAIL holidays %', v->'holidays';
  end if;
  if jsonb_array_length(v->'calendars') <> 2 then raise exception 'FAIL calendars should be the 2 active ones of org 1: %', v->'calendars'; end if;
  if (v->'calendars'->0->>'is_mine')::boolean is not true then raise exception 'FAIL the default calendar is listed first as mine'; end if;
  if jsonb_array_length(v->'taken') <> 0 then raise exception 'FAIL taken should be empty without holiday rows'; end if;

  -- 2. Another active calendar by id; an inactive or other-organization calendar is refused.
  v := wfo.fn_my_holidays(2026, 'c0000000-0000-0000-0000-000000000001');
  if v->'calendar'->>'name' <> 'Organization default' or v->'holidays'->0->>'holiday_name' <> 'Christmas Day' then raise exception 'FAIL chosen calendar'; end if;
  if not pg_temp.fails($q$select wfo.fn_my_holidays(2026, 'c0000000-0000-0000-0000-000000000099')$q$, '22023') then raise exception 'FAIL inactive calendar read'; end if;
  if not pg_temp.fails($q$select wfo.fn_my_holidays(2026, 'c0000000-0000-0000-0000-000000000200')$q$, '22023') then raise exception 'FAIL cross-organization calendar read'; end if;
  if not pg_temp.fails($q$select wfo.fn_my_holidays(1999)$q$, '22023') then raise exception 'FAIL year range'; end if;
  reset role;

  -- 3. No work location -> organization default.
  update wfo.wfo_employee set work_location_id = null where employee_id = 'e0000000-0000-0000-0000-000000000001';
  set local role authenticated;
  if wfo.fn_my_holidays(2026)->'calendar'->>'name' <> 'Organization default' then raise exception 'FAIL fallback to organization default'; end if;
  reset role;

  -- 4. Without WFO_MY_LEAVE or WFO_MY_TIMESHEET READ the call is refused (U6's fixture grants are removed first).
  delete from admin.test_grant where auth_uid = '00000000-0000-0000-0000-000000000006';
  perform set_config('test.uid', '00000000-0000-0000-0000-000000000006', true);
  set local role authenticated;
  if not pg_temp.fails('select wfo.fn_my_holidays(2026)', '42501') then raise exception 'FAIL caller without a grant read holidays'; end if;

  -- 5. Table RLS unchanged: an employee still reads no holiday rows directly.
  perform set_config('test.uid', '00000000-0000-0000-0000-000000000001', true);
  if (select count(*) from wfo.wfo_holiday) <> 0 then raise exception 'FAIL wfo_holiday RLS was widened'; end if;
  reset role;

  -- 6. anon cannot execute.
  set local role anon;
  if not pg_temp.fails('select wfo.fn_my_holidays(2026)', '42501') then raise exception 'FAIL anon executed'; end if;
  reset role;
  raise notice 'ALL MY HOLIDAYS ASSERTIONS PASSED';
end $t$;
rollback;
