-- DISPOSABLE LOCAL ASSERTIONS. Run after fixture + legacy snapshot + 00 + 01.
\set ON_ERROR_STOP on
\set U1 '00000000-0000-0000-0000-000000000001'
\set U2 '00000000-0000-0000-0000-000000000002'
\set U3 '00000000-0000-0000-0000-000000000003'
\set U4 '00000000-0000-0000-0000-000000000004'
\set U5 '00000000-0000-0000-0000-000000000005'
\set U6 '00000000-0000-0000-0000-000000000006'
\set U7 '00000000-0000-0000-0000-000000000007'
\set W1 '2026-06-15'
\set P1 '00000000-0000-0000-0000-0000000000a1'
\set P2 '00000000-0000-0000-0000-0000000000a2'
\set P3 '00000000-0000-0000-0000-0000000000a3'
\set PX '00000000-0000-0000-0000-0000000000a9'
\set PC '00000000-0000-0000-0000-0000000000a4'
\set PD '00000000-0000-0000-0000-0000000000a5'

create function pg_temp.as_user(u text, o int) returns void language sql as $$ select set_config('test.uid', u, false), set_config('test.org', o::text, false) $$;
-- The statement must fail AND the error must contain the fragment (an unrelated error is a FAIL, not a PASS).
create function pg_temp.expect_fail(p_label text, p_sql text, p_frag text) returns void language plpgsql as $$
begin
  begin execute p_sql;
  exception when others then
    if sqlerrm like '%' || p_frag || '%' then raise notice 'PASS (rejected) %: %', p_label, sqlerrm; return; end if;
    raise exception 'FAIL %: wrong error [%], wanted [%]', p_label, sqlerrm, p_frag;
  end;
  raise exception 'FAIL %: statement succeeded but must be rejected', p_label;
end $$;
create function pg_temp.expect_eq(p_label text, p_sql text, p_want text) returns void language plpgsql as $$
declare v text; begin execute p_sql into v;
  if v is distinct from p_want then raise exception 'FAIL %: expected [%], got [%]', p_label, p_want, v; end if;
  raise notice 'PASS %: %', p_label, v; end $$;
-- Run as the authenticated role: the statement must be refused by privileges, not by a trigger.
create function pg_temp.denied(p_label text, p_sql text) returns void language plpgsql as $$
begin
  begin execute p_sql; exception when insufficient_privilege then raise notice 'PASS (permission denied) %', p_label; return; end;
  raise exception 'FAIL %: statement ran as authenticated but must be refused', p_label;
end $$;

\echo == migration: legacy ids and data survive (2 rows, every original column equal; decision_note carried into rejection_reason)
select pg_temp.expect_eq('legacy rows preserved', $q$select count(*)::text from public.legacy_snapshot s join wfo.wfo_timesheet t using (timesheet_id)
  where (t.organization_id, t.employee_id, t.week_start, t.status, t.total_hours, t.note, t.submitted_at, t.decided_at, t.rejection_reason, t.created_at, t.updated_at)
        is not distinct from (s.organization_id, s.employee_id, s.week_start, s.status, s.total_hours, s.note, s.submitted_at, s.decided_at, s.decision_note, s.created_at, s.updated_at)$q$, '2');
select pg_temp.expect_eq('legacy approved row stays frozen at 40h', $q$select total_hours::text from wfo.wfo_timesheet where timesheet_id = '11111111-0000-0000-0000-000000000001'$q$, '40');
select pg_temp.expect_fail('legacy approved row is locked', $q$update wfo.wfo_timesheet set note = 'edited' where timesheet_id = '11111111-0000-0000-0000-000000000001'$q$, 'locked');
select pg_temp.expect_eq('WFO_MY_TIMESHEET registered once', $q$select count(*)::text from admin.application_interface where interface_code = 'WFO_MY_TIMESHEET' and route = '/wfo/me/timesheets' and component_key = 'wfo.my-timesheet' and interface_type = 'PAGE' and module_id = 19$q$, '1');
select pg_temp.expect_eq('Team/HR/Report rows reused, not duplicated', $q$select count(*)::text from admin.application_interface where interface_code in ('WFO_TEAM_TIMESHEET','WFO_HR_TIMESHEET','WFO_RPT_TIMESHEET')$q$, '3');
select pg_temp.expect_eq('no role privileges inserted', $q$select count(*)::text from admin.role_interface_privilege$q$, '0');

\echo == employee E1: assigned projects only; empty submission
select pg_temp.as_user(:'U1', 1);
select pg_temp.expect_eq('E1 has no timesheet yet', $q$select (wfo.fn_my_timesheet('2026-06-15')->'timesheet')::text$q$, 'null');
select pg_temp.expect_eq('only assigned projects offered (P1,P3)', $q$select string_agg(p->>'project_code', ',' order by p->>'project_code') from jsonb_array_elements(wfo.fn_my_timesheet('2026-06-15')->'assigned_projects') p$q$, 'P1,P3');
select pg_temp.expect_fail('submit with no timesheet', $q$select wfo.fn_submit_my_timesheet('2026-06-15')$q$, 'empty timesheet');
select wfo.fn_save_my_timesheet(:'W1', '[]'::jsonb, 'nothing yet') is not null as saved_empty;
select pg_temp.expect_fail('submit empty draft', $q$select wfo.fn_submit_my_timesheet('2026-06-15')$q$, 'empty timesheet');
select pg_temp.expect_fail('week must be a Monday', $q$select wfo.fn_my_timesheet('2026-06-16')$q$, 'Monday');

\echo == save draft; weekly total is server-calculated
select pg_temp.expect_eq('save draft total = 8 + 7.5 + 4', format($q$select (wfo.fn_save_my_timesheet('2026-06-15',
  '[{"project_id":"%s","work_date":"2026-06-15","hours":8,"description":"Build"},{"project_id":"%s","work_date":"2026-06-16","hours":7.5},{"project_id":"%s","work_date":"2026-06-15","hours":4,"is_billable":false}]'::jsonb, 'wk note')->'timesheet'->>'total_hours')$q$, :'P1', :'P1', :'P3'), '19.50');
select pg_temp.expect_eq('draft status', $q$select wfo.fn_my_timesheet('2026-06-15')->'timesheet'->>'status'$q$, 'draft');
select pg_temp.expect_eq('billable default from project, explicit false kept', $q$select string_agg((e->>'is_billable'), ',' order by e->>'work_date', e->>'project_code') from jsonb_array_elements(wfo.fn_my_timesheet('2026-06-15')->'entries') e$q$, 'true,false,true');
reset all;
update wfo.wfo_timesheet set total_hours = 99 where employee_id = 'e0000000-0000-0000-0000-000000000001' and week_start = '2026-06-15';
select pg_temp.expect_eq('client-written total_hours is overridden', $q$select total_hours::text from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000001' and week_start = '2026-06-15'$q$, '19.50');
insert into wfo.wfo_timesheet (organization_id, employee_id, week_start, total_hours, status) values (1, 'e0000000-0000-0000-0000-000000000006', '2026-06-22', 99, 'draft');
select pg_temp.expect_eq('inserted total_hours forced to 0', $q$select total_hours::text from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000006' and week_start = '2026-06-22'$q$, '0');
select pg_temp.expect_fail('timesheets are created as draft', $q$insert into wfo.wfo_timesheet (organization_id, employee_id, week_start, status) values (1, 'e0000000-0000-0000-0000-000000000006', '2026-06-29', 'approved')$q$, 'created as draft');
delete from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000006' and week_start = '2026-06-22';

\echo == entry rules (each failed save must leave the saved week untouched)
select pg_temp.as_user(:'U1', 1);
select pg_temp.expect_fail('unassigned project', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":1}]'::jsonb, null)$q$, :'P2'), 'not assigned');
select pg_temp.expect_fail('cross-organization project', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":1}]'::jsonb, null)$q$, :'PX'), 'not assigned');
select pg_temp.expect_fail('date before the week', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-14","hours":1}]'::jsonb, null)$q$, :'P1'), 'outside the week');
select pg_temp.expect_fail('date after the week', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-22","hours":1}]'::jsonb, null)$q$, :'P1'), 'outside the week');
select pg_temp.expect_fail('a single entry above 24h', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":25}]'::jsonb, null)$q$, :'P1'), 'exceed 24');
select pg_temp.expect_fail('zero hours', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":0}]'::jsonb, null)$q$, :'P1'), 'hours_check');
select pg_temp.expect_fail('combined daily total above 24h', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":15},{"project_id":"%s","work_date":"2026-06-15","hours":10}]'::jsonb, null)$q$, :'P1', :'P3'), 'exceed 24');
select pg_temp.expect_fail('two entries for one project and day', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":1},{"project_id":"%s","work_date":"2026-06-15","hours":2}]'::jsonb, null)$q$, :'P1', :'P1'), 'duplicate key');
select pg_temp.expect_eq('saved week untouched after failures', $q$select (wfo.fn_my_timesheet('2026-06-15')->'timesheet'->>'total_hours') || '/' || jsonb_array_length(wfo.fn_my_timesheet('2026-06-15')->'entries')$q$, '19.50/3');
select pg_temp.expect_fail('entries must be an array', $q$select wfo.fn_save_my_timesheet('2026-06-15', '{}'::jsonb, null)$q$, 'JSON array');

\echo == employee sees only their own timesheet
select pg_temp.as_user(:'U6', 1);
select pg_temp.expect_eq('E2 sees no timesheet of E1', $q$select (wfo.fn_my_timesheet('2026-06-15')->'timesheet')::text$q$, 'null');
select wfo.fn_save_my_timesheet(:'W1', format('[{"project_id":"%s","work_date":"2026-06-15","hours":6}]', :'P1')::jsonb, null) is not null as e2_saved;
select pg_temp.expect_eq('E2 reads only own total', $q$select wfo.fn_my_timesheet('2026-06-15')->'timesheet'->>'total_hours'$q$, '6.00');
set role authenticated;
select pg_temp.expect_eq('E2 table read (RLS) = own row only', $q$select count(*)::text from wfo.wfo_timesheet$q$, '1');
select pg_temp.expect_eq('E2 entries read (RLS) = own only', $q$select count(*)::text from wfo.wfo_timesheet_entry$q$, '1');
reset role;
select pg_temp.as_user(:'U1', 1);
set role authenticated;
select pg_temp.expect_eq('E1 table read (RLS) = own row only', $q$select count(*)::text from wfo.wfo_timesheet where organization_id = 1$q$, '1');
select pg_temp.expect_eq('E1 authenticated can call the function', $q$select wfo.fn_my_timesheet('2026-06-15')->'timesheet'->>'status'$q$, 'draft');
reset role;
set role anon;
select pg_temp.expect_fail('anon cannot execute', $q$select wfo.fn_my_timesheet('2026-06-15')$q$, 'permission denied');
reset role;

\echo == project eligibility (E2): cancelled project refused, completed project valid, cancelled assignment refused
select pg_temp.as_user(:'U6', 1);
select pg_temp.expect_fail('cancelled project (assignment is active)', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":1}]'::jsonb, null)$q$, :'PC'), 'project is cancelled');
select pg_temp.expect_fail('cancelled assignment', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":1}]'::jsonb, null)$q$, :'P3'), 'not assigned');
select pg_temp.expect_eq('offered: completed project yes; cancelled project and cancelled assignment no', $q$select string_agg(p->>'project_code', ',' order by p->>'project_code') from jsonb_array_elements(wfo.fn_my_timesheet('2026-06-15')->'assigned_projects') p$q$, 'P1,PD');
select pg_temp.expect_eq('completed project valid inside its assignment window', format($q$select (wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":6},{"project_id":"%s","work_date":"2026-06-16","hours":2}]'::jsonb, null)->'timesheet'->>'total_hours')$q$, :'P1', :'PD'), '8.00');
select wfo.fn_save_my_timesheet(:'W1', format('[{"project_id":"%s","work_date":"2026-06-15","hours":6}]', :'P1')::jsonb, null) is not null as e2_restored;
reset all;
select pg_temp.expect_fail('table-level: cancelled project', format($q$insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, project_id, work_date, hours) select timesheet_id, 1, employee_id, '%s', '2026-06-17', 1 from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000006' and week_start = '2026-06-15'$q$, :'PC'), 'project is cancelled');

\echo == read visibility: reporting never sees drafts; HR sees drafts only in its own organization
-- State now: E1 draft (3 entries), E2 draft (1 entry). Nothing submitted yet.
select pg_temp.as_user(:'U7', 1);
set role authenticated;
select pg_temp.expect_eq('reporting: no draft timesheets', $q$select count(*)::text from wfo.wfo_timesheet$q$, '0');
select pg_temp.expect_eq('reporting: no draft entry details', $q$select count(*)::text from wfo.wfo_timesheet_entry$q$, '0');
select pg_temp.expect_eq('reporting: no draft history', $q$select count(*)::text from wfo.wfo_timesheet_history$q$, '0');
reset role;
select pg_temp.as_user(:'U3', 1);
set role authenticated;
select pg_temp.expect_eq('HR reads drafts in the active organization', $q$select count(*)::text from wfo.wfo_timesheet where status = 'draft'$q$, '2');
select pg_temp.expect_eq('HR reads draft entry details', $q$select count(*)::text from wfo.wfo_timesheet_entry$q$, '4');
select pg_temp.expect_eq('HR reads draft history', $q$select count(*)::text from wfo.wfo_timesheet_history$q$, '2');
reset role;
select pg_temp.as_user(:'U5', 2);
set role authenticated;
select pg_temp.expect_eq('cross-org HR (org 2) sees none of org 1', $q$select count(*)::text from wfo.wfo_timesheet where employee_id in ('e0000000-0000-0000-0000-000000000001','e0000000-0000-0000-0000-000000000006')$q$, '0');
select pg_temp.expect_eq('cross-org HR sees no org 1 entries', $q$select count(*)::text from wfo.wfo_timesheet_entry where organization_id = 1$q$, '0');
reset role;
select pg_temp.as_user(:'U3', 2);
set role authenticated;
select pg_temp.expect_eq('org-1 HR acting in org 2 (no grant there) sees nothing', $q$select count(*)::text from wfo.wfo_timesheet$q$, '0');
reset role;

\echo == submit locks
select pg_temp.as_user(:'U1', 1);
select pg_temp.expect_eq('E1 submit', $q$select wfo.fn_submit_my_timesheet('2026-06-15')->'timesheet'->>'status'$q$, 'submitted');
select pg_temp.expect_eq('submitted_by recorded', $q$select submitted_by::text from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000001' and week_start = '2026-06-15'$q$, '101');
select pg_temp.expect_fail('save after submit', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":1}]'::jsonb, null)$q$, :'P1'), 'locked');
select pg_temp.expect_fail('submit twice', $q$select wfo.fn_submit_my_timesheet('2026-06-15')$q$, 'cannot be submitted');
reset all;
select pg_temp.expect_fail('table-level: entry update on submitted', $q$update wfo.wfo_timesheet_entry set hours = 1 where timesheet_id in (select timesheet_id from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000001' and week_start = '2026-06-15')$q$, 'locked');
select pg_temp.expect_fail('table-level: entry delete on submitted', $q$delete from wfo.wfo_timesheet_entry where timesheet_id in (select timesheet_id from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000001' and week_start = '2026-06-15')$q$, 'locked');
select pg_temp.expect_fail('table-level: note edit on submitted', $q$update wfo.wfo_timesheet set note = 'x' where employee_id = 'e0000000-0000-0000-0000-000000000001' and week_start = '2026-06-15'$q$, 'locked');
select pg_temp.expect_fail('table-level: entry insert on submitted', format($q$insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, project_id, work_date, hours) select timesheet_id, 1, employee_id, '%s', '2026-06-17', 1 from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000001' and week_start = '2026-06-15'$q$, :'P1'), 'locked');
select pg_temp.as_user(:'U6', 1);
select pg_temp.expect_eq('E2 submit', $q$select wfo.fn_submit_my_timesheet('2026-06-15')->'timesheet'->>'status'$q$, 'submitted');
select set_config('test.uid', :'U1', false) is not null as back_to_e1;
select pg_temp.as_user(:'U7', 1);
set role authenticated;
select pg_temp.expect_eq('reporting reads submitted timesheets', $q$select count(*)::text from wfo.wfo_timesheet$q$, '2');
select pg_temp.expect_eq('reporting reads submitted entry details', $q$select count(*)::text from wfo.wfo_timesheet_entry$q$, '4');
reset role;
select id as ts_e1 from (select timesheet_id as id from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000001' and week_start = '2026-06-15') x \gset
select timesheet_id as ts_e2 from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000006' and week_start = '2026-06-15' \gset

\echo == manager reviews direct reports only
select pg_temp.as_user(:'U2', 1);
select pg_temp.expect_eq('manager lists only direct reports', $q$select string_agg(t->>'last_name', ',') from jsonb_array_elements(wfo.fn_team_timesheets('2026-06-15')) t$q$, 'Employee');
select pg_temp.expect_eq('manager can_approve on a report', $q$select (wfo.fn_team_timesheets('2026-06-15')->0->>'can_approve')$q$, 'true');
select pg_temp.expect_eq('team list shows entries', $q$select jsonb_array_length(wfo.fn_team_timesheets('2026-06-15')->0->'entries')::text$q$, '3');
select pg_temp.expect_fail('manager cannot approve a non-report', format($q$select wfo.fn_review_timesheet('%s', 'approved')$q$, :'ts_e2'), 'Not authorized to review');
select pg_temp.expect_fail('unknown status filter', $q$select wfo.fn_team_timesheets('2026-06-15', 'draft')$q$, 'Unknown status');
select pg_temp.expect_fail('rejection needs a reason (null)', format($q$select wfo.fn_review_timesheet('%s', 'rejected')$q$, :'ts_e1'), 'needs a reason');
select pg_temp.expect_fail('rejection needs a reason (blank)', format($q$select wfo.fn_review_timesheet('%s', 'rejected', '   ')$q$, :'ts_e1'), 'needs a reason');
select pg_temp.expect_fail('unknown decision', format($q$select wfo.fn_review_timesheet('%s', 'maybe')$q$, :'ts_e1'), 'Unknown decision');
select pg_temp.expect_eq('manager rejects with a reason', format($q$select wfo.fn_review_timesheet('%s', 'rejected', 'Wrong project on Monday')->>'status'$q$, :'ts_e1'), 'rejected');
select pg_temp.expect_fail('already decided', format($q$select wfo.fn_review_timesheet('%s', 'approved')$q$, :'ts_e1'), 'Only submitted');

\echo == rejected timesheet is corrected and resubmitted
select pg_temp.as_user(:'U1', 1);
select pg_temp.expect_eq('E1 sees the rejection', $q$select (wfo.fn_my_timesheet('2026-06-15')->'timesheet'->>'status') || '|' || (wfo.fn_my_timesheet('2026-06-15')->'timesheet'->>'rejection_reason') || '|' || (wfo.fn_my_timesheet('2026-06-15')->'timesheet'->>'editable')$q$, 'rejected|Wrong project on Monday|true');
select pg_temp.expect_eq('correction reopens as draft, revision 2', format($q$select (r->'timesheet'->>'status') || '|' || (r->'timesheet'->>'revision_number') || '|' || (r->'timesheet'->>'total_hours')
  from (select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":8}]'::jsonb, 'fixed') r) x$q$, :'P1'), 'draft|2|8.00');
select pg_temp.expect_eq('resubmitted', $q$select wfo.fn_submit_my_timesheet('2026-06-15')->'timesheet'->>'status'$q$, 'submitted');
select pg_temp.as_user(:'U2', 1);
select pg_temp.expect_eq('manager approves', format($q$select wfo.fn_review_timesheet('%s', 'approved')->>'status'$q$, :'ts_e1'), 'approved');
reset all;
select pg_temp.expect_eq('history of E1 timesheet', format($q$select string_agg(event_type, ',' order by occurred_at, history_id) from wfo.wfo_timesheet_history where timesheet_id = '%s'$q$, :'ts_e1'), 'created,submitted,rejected,reopened,submitted,approved');
select pg_temp.expect_eq('decision recorded', format($q$select (decided_by::text) || '|' || (rejection_reason is null)::text from wfo.wfo_timesheet where timesheet_id = '%s'$q$, :'ts_e1'), '102|true');

\echo == approved timesheet is immutable
select pg_temp.as_user(:'U1', 1);
select pg_temp.expect_fail('save after approval', format($q$select wfo.fn_save_my_timesheet('2026-06-15', '[{"project_id":"%s","work_date":"2026-06-15","hours":1}]'::jsonb, null)$q$, :'P1'), 'locked');
reset all;
select pg_temp.expect_fail('approved -> draft', format($q$update wfo.wfo_timesheet set status = 'draft' where timesheet_id = '%s'$q$, :'ts_e1'), 'Invalid timesheet status change');
select pg_temp.expect_fail('approved note edit', format($q$update wfo.wfo_timesheet set note = 'x' where timesheet_id = '%s'$q$, :'ts_e1'), 'locked');
select pg_temp.expect_fail('approved revision edit', format($q$update wfo.wfo_timesheet set revision_number = 9 where timesheet_id = '%s'$q$, :'ts_e1'), 'locked');
select pg_temp.expect_fail('approved entry delete', format($q$delete from wfo.wfo_timesheet_entry where timesheet_id = '%s'$q$, :'ts_e1'), 'locked');
select pg_temp.expect_fail('week_start immutable', format($q$update wfo.wfo_timesheet set week_start = '2026-06-22' where timesheet_id = '%s'$q$, :'ts_e1'), 'immutable');

\echo == HR approves anyone in the organization; nobody reviews their own
select pg_temp.as_user(:'U3', 1);
select pg_temp.expect_eq('HR lists the whole organization', $q$select string_agg(t->>'last_name', ',' order by t->>'last_name') from jsonb_array_elements(wfo.fn_team_timesheets('2026-06-15')) t$q$, 'Employee,Other');
select pg_temp.expect_eq('HR status filter', $q$select jsonb_array_length(wfo.fn_team_timesheets('2026-06-15', 'submitted'))::text$q$, '1');
select pg_temp.expect_eq('HR approves a non-report', format($q$select wfo.fn_review_timesheet('%s', 'approved')->>'status'$q$, :'ts_e2'), 'approved');
-- employee without approval rights, and managers/HR on their own sheet
select pg_temp.as_user(:'U1', 1);
select pg_temp.expect_fail('employee reviewing own', format($q$select wfo.fn_review_timesheet('%s', 'approved')$q$, :'ts_e1'), 'own timesheet');
select pg_temp.expect_fail('employee has no team list', $q$select wfo.fn_team_timesheets('2026-06-15')$q$, 'Not authorized to view team');
select pg_temp.as_user(:'U2', 1);
select wfo.fn_save_my_timesheet(:'W1', format('[{"project_id":"%s","work_date":"2026-06-15","hours":3}]', :'P1')::jsonb, null) is not null as m1_saved;
select wfo.fn_submit_my_timesheet(:'W1') is not null as m1_submitted;
select timesheet_id as ts_m1 from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000002' and week_start = '2026-06-15' \gset
select pg_temp.expect_fail('manager approving own', format($q$select wfo.fn_review_timesheet('%s', 'approved')$q$, :'ts_m1'), 'own timesheet');
select pg_temp.as_user(:'U3', 1);
select wfo.fn_save_my_timesheet(:'W1', format('[{"project_id":"%s","work_date":"2026-06-15","hours":2}]', :'P1')::jsonb, null) is not null as h1_saved;
select wfo.fn_submit_my_timesheet(:'W1') is not null as h1_submitted;
select timesheet_id as ts_h1 from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000003' and week_start = '2026-06-15' \gset
select pg_temp.expect_fail('HR approving own', format($q$select wfo.fn_review_timesheet('%s', 'approved')$q$, :'ts_h1'), 'own timesheet');
select pg_temp.expect_eq('HR cannot approve own even if listed', $q$select (t->>'can_approve') from jsonb_array_elements(wfo.fn_team_timesheets('2026-06-15')) t where t->>'last_name' = 'HR'$q$, 'false');
select pg_temp.as_user(:'U2', 1);
reset all;
select set_config('test.uid', :'U2', false), set_config('test.org', '1', false) is not null as acting_as_m1;
select pg_temp.expect_fail('table-level self approval', format($q$update wfo.wfo_timesheet set status = 'approved' where timesheet_id = '%s'$q$, :'ts_m1'), 'own timesheet');

\echo == organization boundary
select pg_temp.as_user(:'U4', 2);
select wfo.fn_save_my_timesheet(:'W1', format('[{"project_id":"%s","work_date":"2026-06-15","hours":5}]', :'PX')::jsonb, null) is not null as x1_saved;
select wfo.fn_submit_my_timesheet(:'W1') is not null as x1_submitted;
select timesheet_id as ts_x1 from wfo.wfo_timesheet where employee_id = 'e0000000-0000-0000-0000-000000000004' and week_start = '2026-06-15' \gset
select pg_temp.as_user(:'U3', 1);
select pg_temp.expect_fail('HR of org 1 cannot see an org 2 timesheet', format($q$select wfo.fn_review_timesheet('%s', 'approved')$q$, :'ts_x1'), 'not found');
select pg_temp.expect_eq('HR list never contains org 2', format($q$select count(*)::text from jsonb_array_elements(wfo.fn_team_timesheets('2026-06-15')) t where t->>'timesheet_id' = '%s'$q$, :'ts_x1'), '0');
select pg_temp.as_user(:'U3', 2);
select pg_temp.expect_fail('HR of org 1 acting in org 2 has no grant there', format($q$select wfo.fn_review_timesheet('%s', 'approved')$q$, :'ts_x1'), 'Not authorized');
select pg_temp.as_user(:'U5', 2);
select pg_temp.expect_fail('HR of org 2 cannot see an org 1 timesheet', format($q$select wfo.fn_review_timesheet('%s', 'approved')$q$, :'ts_h1'), 'not found');
select pg_temp.expect_fail('HR2 has no employee-timesheet privilege', $q$select wfo.fn_my_timesheet('2026-06-15')$q$, 'Not authorized to view');
select pg_temp.expect_eq('HR of org 2 approves org 2', format($q$select wfo.fn_review_timesheet('%s', 'approved')->>'status'$q$, :'ts_x1'), 'approved');

\echo == direct writes by authenticated fail
select pg_temp.as_user(:'U1', 1);
set role authenticated;
select pg_temp.denied('insert wfo_timesheet', $q$insert into wfo.wfo_timesheet (organization_id, employee_id, week_start) values (1, 'e0000000-0000-0000-0000-000000000001', '2026-07-06')$q$);
select pg_temp.denied('update wfo_timesheet', $q$update wfo.wfo_timesheet set note = 'x'$q$);
select pg_temp.denied('delete wfo_timesheet', $q$delete from wfo.wfo_timesheet$q$);
select pg_temp.denied('insert entry', format($q$insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, project_id, work_date, hours) values ('%s', 1, 'e0000000-0000-0000-0000-000000000001', '%s', '2026-06-16', 1)$q$, :'ts_e1', :'P1'));
select pg_temp.denied('update entry', $q$update wfo.wfo_timesheet_entry set hours = 1$q$);
select pg_temp.denied('delete entry', $q$delete from wfo.wfo_timesheet_entry$q$);
select pg_temp.denied('insert history', format($q$insert into wfo.wfo_timesheet_history (organization_id, timesheet_id, employee_id, event_type, to_status, total_hours, revision_number) values (1, '%s', 'e0000000-0000-0000-0000-000000000001', 'created', 'draft', 0, 1)$q$, :'ts_e1'));
select pg_temp.denied('update history', $q$update wfo.wfo_timesheet_history set reason = 'x'$q$);
select pg_temp.denied('delete history', $q$delete from wfo.wfo_timesheet_history$q$);
select pg_temp.denied('truncate wfo_timesheet', $q$truncate wfo.wfo_timesheet$q$);
select pg_temp.denied('execute trigger function', $q$select wfo.fn_wfo_timesheet_guard()$q$);
reset role;

\echo == history is immutable even for the table owner
reset all;
select pg_temp.expect_fail('history update', $q$update wfo.wfo_timesheet_history set reason = 'x'$q$, 'immutable');
select pg_temp.expect_fail('history delete', $q$delete from wfo.wfo_timesheet_history$q$, 'immutable');
select pg_temp.expect_fail('history truncate', $q$truncate wfo.wfo_timesheet_history$q$, 'immutable');

\echo == organization deletion path (admin.fn_delete_organization_cascade deletes wfo_timesheet by organization)
delete from wfo.wfo_timesheet where organization_id = 2;
select pg_temp.expect_eq('cascade removed org 2 entries and history', $q$select ((select count(*) from wfo.wfo_timesheet_entry where organization_id = 2) + (select count(*) from wfo.wfo_timesheet_history where organization_id = 2))::text$q$, '0');
select pg_temp.expect_eq('org 1 untouched by that delete', $q$select count(*)::text from wfo.wfo_timesheet where organization_id = 1$q$, '4');
\echo ALL TIMESHEET ASSERTIONS PASSED
