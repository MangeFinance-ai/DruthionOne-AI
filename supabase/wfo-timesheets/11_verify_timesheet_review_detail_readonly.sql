-- READ ONLY. Verify 20261022160000_wfo_timesheet_review_detail_PROPOSED.sql after it is applied.
-- Every statement is a SELECT; nothing is written.

-- 1. Signature, security, search_path, body fingerprint.
select p.oid::regprocedure as signature, p.prosecdef as security_definer, p.provolatile as volatility,
       p.proconfig as settings, md5(pg_get_functiondef(p.oid)) as live_md5
from pg_proc p
where p.oid = to_regprocedure('wfo.fn_timesheet_review_detail(uuid)');

-- 2. Grants: expect authenticated = true, anon = false, and no PUBLIC (grantee 0) row.
select has_function_privilege('authenticated', 'wfo.fn_timesheet_review_detail(uuid)', 'EXECUTE') as authenticated_execute,
       has_function_privilege('anon', 'wfo.fn_timesheet_review_detail(uuid)', 'EXECUTE')          as anon_execute,
       exists (select 1 from pg_proc p, aclexplode(p.proacl) a
               where p.oid = to_regprocedure('wfo.fn_timesheet_review_detail(uuid)') and a.grantee = 0) as public_execute;

-- 3. Table RLS unchanged: the policy list on the three timesheet tables (expect no manager policy).
select tablename, policyname, cmd, permissive, qual
from pg_policies
where schemaname = 'wfo' and tablename in ('wfo_timesheet','wfo_timesheet_entry','wfo_timesheet_history')
order by tablename, policyname;

-- 4. The reported case: Poorna Chodavarapu (EMP-000006), week of 2026-10-19. The stored entries the
--    drawer must now show, and how many of them fn_team_timesheets' INNER JOIN on mfin.project drops.
select t.timesheet_id, t.status, t.total_hours,
       count(en.entry_id)                                                   as stored_entries,
       coalesce(sum(en.hours), 0)                                           as stored_hours,
       count(en.entry_id) filter (where pr.id is null)                      as entries_hidden_by_team_list,
       coalesce(sum(en.hours) filter (where pr.id is null), 0)              as hours_hidden_by_team_list
from wfo.wfo_timesheet t
join wfo.wfo_employee e on e.organization_id = t.organization_id and e.employee_id = t.employee_id
left join wfo.wfo_timesheet_entry en on en.timesheet_id = t.timesheet_id
left join mfin.project pr on pr.id = en.project_id and pr.organization_id = en.organization_id
where e.employee_number = 'EMP-000006' and t.week_start = date '2026-10-19'
group by t.timesheet_id, t.status, t.total_hours;
