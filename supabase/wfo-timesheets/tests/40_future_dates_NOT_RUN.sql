-- SQL behaviour tests for the future-date rules in 20261022140000 (entry guard, submit, fn_my_timesheet).
-- NOT RUN: this checkout has no local PostgreSQL / Docker database. Never run against Supabase.
--
-- Prerequisites (disposable local database only): the identities and admin.test_grant stand-in from
-- tests/00_fixture.sql, admin.organization with a nullable time_zone column, mfin.project, the live
-- timesheet tables and triggers, and 20261022140000 applied. U1 Eve (E1) is an active employee of
-- organization 1 with WFO_MY_TIMESHEET READ/UPDATE. Dates are computed from the organization's own
-- "today", so the file holds on any day of the week; the Friday boundary is asserted on the helpers.
\set ON_ERROR_STOP on
begin;
update admin.organization set time_zone = null where organization_id = 1;   -- falls back to Asia/Kolkata

create function pg_temp.save(p_week date, p_rows text) returns jsonb language sql as $$
  select wfo.fn_save_my_timesheet(p_week, p_rows::jsonb, null) $$;
create function pg_temp.fails_with(p_sql text, p_errcode text, p_message_prefix text) returns boolean language plpgsql as $$
begin
  execute p_sql; return false;
exception when others then
  if sqlstate <> p_errcode or position(p_message_prefix in sqlerrm) <> 1 then
    raise exception 'expected % "%…" but got % "%"', p_errcode, p_message_prefix, sqlstate, sqlerrm;
  end if;
  return true;
end $$;

do $t$
declare
  v_today date := wfo.fn_timesheet_local_date(1, now());
  v_this  date := date_trunc('week', v_today)::date;     -- Monday of the current week
  v_next  date := v_this + 7;
  v_last  date := v_this - 7;
  v jsonb;
begin
  perform set_config('test.uid', '00000000-0000-0000-0000-000000000001', true);
  perform set_config('test.org', '1', true);
  set local role authenticated;

  -- 1. Time zone: 23:30 IST is still today; 00:00 IST is tomorrow. An unrecognised zone falls back.
  reset role;
  if wfo.fn_timesheet_local_date(1, timestamptz '2026-10-22 18:00:00+00') <> date '2026-10-22' then raise exception 'FAIL 23:30 IST should be 22 Oct'; end if;
  if wfo.fn_timesheet_local_date(1, timestamptz '2026-10-22 18:30:00+00') <> date '2026-10-23' then raise exception 'FAIL 00:00 IST should be 23 Oct'; end if;
  update admin.organization set time_zone = 'UTC' where organization_id = 1;
  if wfo.fn_timesheet_local_date(1, timestamptz '2026-10-22 18:30:00+00') <> date '2026-10-22' then raise exception 'FAIL UTC organization'; end if;
  update admin.organization set time_zone = 'Not/AZone' where organization_id = 1;
  if wfo.fn_timesheet_local_date(1, timestamptz '2026-10-22 18:30:00+00') <> date '2026-10-23' then raise exception 'FAIL bad zone did not fall back to Asia/Kolkata'; end if;
  update admin.organization set time_zone = null where organization_id = 1;
  -- Friday boundary: the week of 19 Oct 2026 may be submitted from Fri 23 Oct, not on Thu 22 Oct.
  if wfo.fn_timesheet_submit_from(date '2026-10-19') <> date '2026-10-23' then raise exception 'FAIL submit_from is not Friday'; end if;
  set local role authenticated;

  -- 2. Future work hours are refused, with the date in the message.
  if not pg_temp.fails_with(format($q$select pg_temp.save(%L, '[{"project_id":null,"row_kind":"internal","work_date":"%s","hours":8,"description":"Ops"}]')$q$, v_next, v_next),
                            '23514', 'You can''t record work hours for a future date (' || to_char(v_next, 'Dy FMDD Mon') || ').') then
    raise exception 'FAIL future work hours were saved';
  end if;

  -- 3. Future leave is allowed, so a future week can be saved as a draft holding no future work hours.
  v := pg_temp.save(v_next, format('[{"project_id":null,"row_kind":"leave","work_date":"%s","hours":8,"description":"Planned leave"}]', v_next));
  if v->'timesheet'->>'status' <> 'draft' then raise exception 'FAIL future leave week not saved as draft'; end if;
  if (v->>'today')::date <> v_today or (v->>'submit_from')::date <> v_next + 4 then raise exception 'FAIL fn_my_timesheet today/submit_from'; end if;

  -- 4. Submitting a week before its Friday is refused with the Friday in the message.
  if not pg_temp.fails_with(format('select wfo.fn_submit_my_timesheet(%L)', v_next), '55000',
                            'You can submit this week from ' || to_char(v_next + 4, 'Dy FMDD Mon') || '.') then
    raise exception 'FAIL a future week was submitted';
  end if;

  -- 5. A past week: work hours save and the week submits.
  perform pg_temp.save(v_last, format('[{"project_id":null,"row_kind":"internal","work_date":"%s","hours":8,"description":"Ops"}]', v_last));
  if wfo.fn_submit_my_timesheet(v_last)->'timesheet'->>'status' <> 'submitted' then raise exception 'FAIL past week did not submit'; end if;

  -- 6. The current week: today's hours save; submit follows the Friday rule for whichever day this runs.
  perform pg_temp.save(v_this, format('[{"project_id":null,"row_kind":"internal","work_date":"%s","hours":8,"description":"Ops"}]', v_today));
  if v_today < v_this + 4 then
    if not pg_temp.fails_with(format('select wfo.fn_submit_my_timesheet(%L)', v_this), '55000', 'You can submit this week from ') then
      raise exception 'FAIL mid-week submit was accepted';
    end if;
  elsif wfo.fn_submit_my_timesheet(v_this)->'timesheet'->>'status' <> 'submitted' then
    raise exception 'FAIL submit on/after Friday was refused';
  end if;

  -- Not covered here: submit's re-check of future work hours in a draft saved before the guard. It is
  -- reachable only on Friday or Saturday of the current week (weekend hours still ahead), so it needs
  -- a controllable now() rather than whatever day this file happens to run.

  reset role;
  raise notice 'ALL FUTURE-DATE ASSERTIONS PASSED';
end $t$;
rollback;
