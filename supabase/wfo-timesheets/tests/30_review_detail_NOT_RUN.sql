-- SQL behaviour tests for wfo.fn_timesheet_review_detail(uuid) (20261022160000).
-- NOT RUN: this checkout has no local PostgreSQL / Docker database. Never run against Supabase.
--
-- Prerequisites (disposable local database only): the identities and the admin.test_grant stand-in for
-- admin.fn_has_interface_privilege_in_org from tests/00_fixture.sql, an mfin.project table, the live
-- wfo_timesheet / wfo_timesheet_entry / wfo_timesheet_history shape with its triggers, and the
-- proposed migrations 20261022140000 and 20261022160000 applied, in that order.
--   U1 Eve  (E1) reports to U2 Mia (E2 manager, WFO_TEAM_TIMESHEET READ)
--   U3 Hana (HR, WFO_HR_TIMESHEET READ)   U6 Eli (no reports, no reviewer grant)
--   U7 report-only reader (WFO_RPT_TIMESHEET READ) -- given an employee row below
\set ON_ERROR_STOP on
begin;

create function pg_temp.as_user(p_uid text, p_org bigint) returns void language sql as $$
  select set_config('test.uid', p_uid, true), set_config('test.org', p_org::text, true) $$;
create function pg_temp.fails(p_sql text, p_errcode text) returns boolean language plpgsql as $$
begin
  execute p_sql; return false;
exception when others then
  if sqlstate <> p_errcode then raise exception 'expected % but got % (%)', p_errcode, sqlstate, sqlerrm; end if;
  return true;
end $$;

insert into wfo.wfo_employee (employee_id, organization_id, first_name, last_name, employee_number, auth_user_id)
values ('e0000000-0000-0000-0000-000000000007', 1, 'Rae', 'Reports', 'EMP-7', '00000000-0000-0000-0000-000000000007')
on conflict do nothing;

-- E1 submits a week of five INTERNAL rows (the reported shape: 43.00 h, no project).
select pg_temp.as_user('00000000-0000-0000-0000-000000000001', 1);
select wfo.fn_save_my_timesheet('2026-10-12', '[
  {"project_id":null,"row_kind":"internal","work_date":"2026-10-12","hours":9,"description":"Ops"},
  {"project_id":null,"row_kind":"internal","work_date":"2026-10-13","hours":8,"description":"Ops"},
  {"project_id":null,"row_kind":"internal","work_date":"2026-10-14","hours":9,"description":"Ops"},
  {"project_id":null,"row_kind":"internal","work_date":"2026-10-15","hours":8,"description":"Ops"},
  {"project_id":null,"row_kind":"internal","work_date":"2026-10-16","hours":9,"description":"Ops"}]'::jsonb, null);
select wfo.fn_submit_my_timesheet('2026-10-12');
-- E1 also keeps a draft for the following week (past dates, so the future-date guard does not apply).
select wfo.fn_save_my_timesheet('2026-10-05', '[{"project_id":null,"row_kind":"internal","work_date":"2026-10-05","hours":4,"description":"Draft"}]'::jsonb, null);

create temp table ids as
select (select timesheet_id from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000001' and week_start = '2026-10-12') as submitted_id,
       (select timesheet_id from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000001' and week_start = '2026-10-05') as draft_id;
grant select on ids to authenticated;

do $t$
declare v jsonb; v_sub uuid := (select submitted_id from ids); v_draft uuid := (select draft_id from ids);
begin
  -- 1. The direct manager sees every entry of a direct report, and the actor name in history.
  perform pg_temp.as_user('00000000-0000-0000-0000-000000000002', 1);
  set local role authenticated;
  v := wfo.fn_timesheet_review_detail(v_sub);
  if jsonb_array_length(v->'entries') <> 5 then raise exception 'FAIL manager saw % entries, expected 5', jsonb_array_length(v->'entries'); end if;
  if (select sum((x->>'hours')::numeric) from jsonb_array_elements(v->'entries') x) <> (v->'timesheet'->>'total_hours')::numeric then
    raise exception 'FAIL entry hours do not add up to the header total';
  end if;
  if v->'entries'->0->>'project_name' <> 'Internal / Administrative' then raise exception 'FAIL internal row not named'; end if;
  if v->>'access' <> 'manager' then raise exception 'FAIL access should be manager'; end if;
  if not exists (select 1 from jsonb_array_elements(v->'history') h where h->>'event_type' = 'submitted' and h->>'actor_name' = 'Eve Employee') then
    raise exception 'FAIL history has no "submitted" event with actor Eve Employee';
  end if;
  -- ...but not a draft, even of a direct report.
  if not pg_temp.fails(format('select wfo.fn_timesheet_review_detail(%L)', v_draft), '42501') then raise exception 'FAIL manager read a draft'; end if;
  reset role;

  -- 2. A manager who is not this employee's manager is refused.
  perform pg_temp.as_user('00000000-0000-0000-0000-000000000006', 1);
  set local role authenticated;
  if not pg_temp.fails(format('select wfo.fn_timesheet_review_detail(%L)', v_sub), '42501') then raise exception 'FAIL non-manager read the sheet'; end if;
  reset role;

  -- 3. HR reads any status, drafts included.
  perform pg_temp.as_user('00000000-0000-0000-0000-000000000003', 1);
  set local role authenticated;
  if jsonb_array_length(wfo.fn_timesheet_review_detail(v_sub)->'entries') <> 5 then raise exception 'FAIL HR did not see the entries'; end if;
  if wfo.fn_timesheet_review_detail(v_draft)->'timesheet'->>'status' <> 'draft' then raise exception 'FAIL HR could not read the draft'; end if;
  reset role;

  -- 4. A report reader sees submitted work but never a draft.
  perform pg_temp.as_user('00000000-0000-0000-0000-000000000007', 1);
  set local role authenticated;
  if wfo.fn_timesheet_review_detail(v_sub)->>'access' <> 'report' then raise exception 'FAIL report reader access'; end if;
  if not pg_temp.fails(format('select wfo.fn_timesheet_review_detail(%L)', v_draft), '42501') then raise exception 'FAIL report reader read a draft'; end if;
  reset role;

  -- 5. Another organization's session never reaches the sheet.
  perform pg_temp.as_user('00000000-0000-0000-0000-000000000005', 2);
  set local role authenticated;
  if not pg_temp.fails(format('select wfo.fn_timesheet_review_detail(%L)', v_sub), 'P0002') then raise exception 'FAIL cross-organization read'; end if;
  reset role;

  -- 6. Table RLS is unchanged: the manager still reads zero entry rows directly.
  perform pg_temp.as_user('00000000-0000-0000-0000-000000000002', 1);
  set local role authenticated;
  if (select count(*) from wfo.wfo_timesheet_entry where timesheet_id = v_sub) <> 0 then raise exception 'FAIL entry RLS was widened'; end if;
  reset role;

  -- 7. anon cannot execute.
  set local role anon;
  if not pg_temp.fails(format('select wfo.fn_timesheet_review_detail(%L)', v_sub), '42501') then raise exception 'FAIL anon executed'; end if;
  reset role;
  raise notice 'ALL REVIEW DETAIL ASSERTIONS PASSED';
end $t$;
rollback;
