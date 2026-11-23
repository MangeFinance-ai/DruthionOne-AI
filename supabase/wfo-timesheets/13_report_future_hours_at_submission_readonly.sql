-- READ ONLY. Existing submitted or approved weeks that contained work hours dated AFTER the day they
-- were submitted (organization time zone; Asia/Kolkata when unset). Nothing is written and no data is
-- changed -- this lists them so they can be reviewed.
--
-- Safe before or after 20261022140000: row_kind is read through to_jsonb(e), so before row kinds exist
-- every row counts as work (as the rule requires); afterwards leave and holiday rows are excluded.
-- An unrecognised stored time zone would make this query fail; the second query lists any such value.
with entry as (
  select e.*, coalesce(to_jsonb(e)->>'row_kind', 'work') as kind
  from wfo.wfo_timesheet_entry e
),
sheet as (
  select t.organization_id, t.timesheet_id, t.employee_id, t.week_start, t.status, t.total_hours,
         t.submitted_at, t.decided_at,
         coalesce(nullif(btrim(o.time_zone), ''), 'Asia/Kolkata') as time_zone
  from wfo.wfo_timesheet t
  join admin.organization o on o.organization_id = t.organization_id
  where t.status in ('submitted','approved') and t.submitted_at is not null
)
select s.organization_id, emp.employee_number, emp.first_name || ' ' || emp.last_name as employee_name,
       s.week_start, s.status, s.total_hours, s.submitted_at,
       (s.submitted_at at time zone s.time_zone)::date as submitted_on_local_date,
       count(en.entry_id)                           as future_work_entries,
       sum(en.hours)                                as future_work_hours,
       min(en.work_date)                            as first_future_date,
       max(en.work_date)                            as last_future_date
from sheet s
join wfo.wfo_employee emp on emp.organization_id = s.organization_id and emp.employee_id = s.employee_id
join entry en on en.timesheet_id = s.timesheet_id
where en.kind not in ('leave','holiday')
  and en.work_date > (s.submitted_at at time zone s.time_zone)::date
group by s.organization_id, emp.employee_number, emp.first_name, emp.last_name, s.week_start, s.status,
         s.total_hours, s.submitted_at, s.time_zone
order by s.week_start desc, employee_name;

-- Stored organization time zones that PostgreSQL does not recognise (expected: no rows).
select o.organization_id, o.time_zone
from admin.organization o
where nullif(btrim(o.time_zone), '') is not null
  and not exists (select 1 from pg_timezone_names z where z.name = btrim(o.time_zone));
