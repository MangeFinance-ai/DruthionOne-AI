-- READ ONLY. Submitted or approved timesheets whose reviewer was a manager rather than an HR or
-- report reader, so those approvals can be rechecked. Nothing is written.
--
-- Run in the Supabase SQL Editor (as the project owner). Reviewer, per sheet:
--   approved  -> the person who decided it (wfo_timesheet.decided_by_auth_user_id);
--   submitted -> the employee's current direct manager (the person whose queue it is waiting in).
-- A reviewer counts as "a manager" when they hold neither WFO_HR_TIMESHEET READ nor WFO_RPT_TIMESHEET
-- READ in the sheet's organization (FULL_ACCESS already expanded by fn_effective_interface_privileges).
--
-- entries_hidden_from_reviewer: entries the old drawer could not show (project-less, or a project that
-- is not an mfin.project row of the same organization). Rows with a non-zero value are the priority.
with sheet as (
  select t.organization_id, t.timesheet_id, t.employee_id, t.week_start, t.status, t.total_hours,
         t.submitted_at, t.decided_at,
         e.employee_number, e.first_name || ' ' || e.last_name as employee_name, e.manager_employee_id,
         case when t.status = 'approved' then t.decided_by_auth_user_id else m.auth_user_id end as reviewer_auth_user_id
  from wfo.wfo_timesheet t
  join wfo.wfo_employee e on e.organization_id = t.organization_id and e.employee_id = t.employee_id
  left join wfo.wfo_employee m on m.organization_id = e.organization_id and m.employee_id = e.manager_employee_id
  where t.status in ('submitted','approved')
),
reviewer as (
  select s.timesheet_id,
         r.employee_number as reviewer_employee_number,
         r.first_name || ' ' || r.last_name as reviewer_name,
         coalesce(r.employee_id = s.manager_employee_id, false) as reviewer_is_direct_manager,
         exists (select 1 from admin.fn_effective_interface_privileges(s.reviewer_auth_user_id, s.organization_id) fp
                 join admin.application_interface ai on ai.interface_id = fp.interface_id
                 join admin.privilege p on p.privilege_id = fp.privilege_id
                 where ai.interface_code = 'WFO_HR_TIMESHEET' and p.privilege_code = 'READ') as reviewer_has_hr_read,
         exists (select 1 from admin.fn_effective_interface_privileges(s.reviewer_auth_user_id, s.organization_id) fp
                 join admin.application_interface ai on ai.interface_id = fp.interface_id
                 join admin.privilege p on p.privilege_id = fp.privilege_id
                 where ai.interface_code = 'WFO_RPT_TIMESHEET' and p.privilege_code = 'READ') as reviewer_has_rpt_read
  from sheet s
  left join lateral (
    select x.* from wfo.wfo_employee x
    where x.organization_id = s.organization_id and x.auth_user_id = s.reviewer_auth_user_id
    order by x.created_at desc limit 1
  ) r on true
  where s.reviewer_auth_user_id is not null
),
entry as (
  select en.timesheet_id,
         count(*)                                         as stored_entries,
         sum(en.hours)                                    as stored_hours,
         count(*) filter (where pr.id is null)            as entries_hidden_from_reviewer,
         coalesce(sum(en.hours) filter (where pr.id is null), 0) as hours_hidden_from_reviewer
  from wfo.wfo_timesheet_entry en
  left join mfin.project pr on pr.id = en.project_id and pr.organization_id = en.organization_id
  group by en.timesheet_id
)
select s.organization_id, s.employee_number, s.employee_name, s.week_start, s.status, s.total_hours,
       s.submitted_at, s.decided_at,
       r.reviewer_name, r.reviewer_employee_number, r.reviewer_is_direct_manager,
       coalesce(en.stored_entries, 0) as stored_entries, coalesce(en.stored_hours, 0) as stored_hours,
       coalesce(en.entries_hidden_from_reviewer, 0) as entries_hidden_from_reviewer,
       coalesce(en.hours_hidden_from_reviewer, 0)   as hours_hidden_from_reviewer
from sheet s
join reviewer r on r.timesheet_id = s.timesheet_id
left join entry en on en.timesheet_id = s.timesheet_id
where not r.reviewer_has_hr_read and not r.reviewer_has_rpt_read
order by coalesce(en.entries_hidden_from_reviewer, 0) desc, s.week_start desc, s.employee_name;
