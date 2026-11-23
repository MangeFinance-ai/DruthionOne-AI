-- PROPOSED -- NOT APPLIED. Round 5 (file 76): the Attendance and leave report (docs/WFO-REPORTS.md). Records itself in supabase_migrations.schema_migrations as 20261112288000 (name wfo_rpt_attendance). Apply after file 73 (64 must be applied: it reads wfo.fn_leave_balance_rows).
-- Return shape: Report in src/features/wfo/contracts/reports.contracts.ts, code ATTENDANCE.
--   wfo.fn_rpt_attendance_core(p_org, p_scope, p_caller, p_filters)   STABLE, no privilege check, internal (revoked from users); the dashboard (file 81) calls it too.
--   wfo.fn_rpt_attendance(p_filters default '{}')                     STABLE, public: fn_rpt_begin('ATTENDANCE') then the core.
--   Internal helpers (revoked from users): wfo.fn_rpt_working_days(org, calendar, from, to), wfo.fn_rpt_att_per(...) one row per employee of the period, wfo.fn_rpt_att_agg(...) the totals of those rows.
-- KPIs (keys): absence_rate, absence_frequency, avg_days_absent, pending_requests, leave_liability, on_leave_today, attendance_rate, hours_per_employee, overtime_rate (unavailable).
-- Charts (ids): absence_trend, leave_by_type, leave_reasons, pending_by_type.
-- Definitions (docs/WFO-REPORTS.md section 4). Employees = people of the scope who were on the books at some point of the period (hire date inside or before it, last working date inside or after it, or no last working date and a current status).
--   Each person is measured over THEIR window: from the later of period start and hire date to the earlier of period end and last working date.
--   Working days = days of that window that are not a weekend day of the person's holiday calendar and not an active non-optional holiday of it. The calendar is the active one of the person's country (wfo.fn_leave_employee_country, file 64), else an active calendar with no country;
--     a person with no calendar is measured Monday to Friday with no holidays.
--   Leave days in the period = approved leave requests overlapping the period (half day = 0.5): a request wholly inside counts its stored days, one that straddles a boundary counts the working days of its calendar inside the period.
--   Absence rate = leave days / working days of all employees x 100. Absence frequency = approved requests STARTING in the period / employees (a ratio). Average days absent = leave days / employees.
--   Pending requests = requests waiting for a decision now (any dates) of the scope. Leave liability = the sum of the POSITIVE balance rows of wfo.fn_leave_balance_rows for the current leave year (a policy's entitlement counts until a ledger ENTITLEMENT row exists). On leave today = approved leave covering today.
--   Attendance rate (INTERIM, until a work-schedule table exists) = approved timesheet DAYS against working days: distinct days with a worked entry (project, internal, training, bench or other; not leave and not holiday rows) in an approved
--     timesheet, per person capped at that person's working days, divided by working days x 100. Empty when there is no approved timesheet. Hours per employee = hours of those entries / employees who have any.
--   Every KPI that has a previous-period equivalent carries "previous" (pending requests, leave liability, on leave today and the two timesheet-free "now" measures have none).
-- Groups under 5 people: fn_rpt_group_people (the points carry the people behind them, the drawn value is days or requests): merged into Other, hidden if Other is under 5. "missing" says how many leave requests could not be placed.
--   leave_reasons: reasons normalised (lower case, spaces collapsed, edge punctuation removed), the top 8; absence_trend scans the period month by month (12 passes; ponytail: fine to a few thousand employees, pre-aggregate monthly if it ever matters).
-- Table: one row per employee of the period (requests, leave days, pending, leave balance of the current year), capped at 2000 rows (truncated = true when more).
-- NOT AVAILABLE: overtime (no standard hours), attendance against a work schedule. Errors as file 73: 28000, 42501, 22023.
begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112288000') then raise exception 'RPT_ATTENDANCE_DRIFT: ledger row 20261112288000 already exists; this file is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') then raise exception 'RPT_ATTENDANCE_DRIFT: file 73 (ledger 20261112285000) is not applied; apply it first. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_begin(text)') is null or to_regprocedure('wfo.fn_rpt_people(bigint,text,uuid,jsonb)') is null or to_regprocedure('wfo.fn_rpt_period(jsonb)') is null
     or to_regprocedure('wfo.fn_rpt_group_people(jsonb,integer)') is null or to_regprocedure('wfo.fn_rpt_working_at(date,date,text,date)') is null or to_regprocedure('wfo.fn_rpt_kpi(text,text,numeric,text,numeric,text,text,text)') is null
     or to_regprocedure('wfo.fn_rpt_chart(text,text,text,text,jsonb,text,integer,integer,integer,text,text)') is null then
    raise exception 'RPT_ATTENDANCE_DRIFT: a file 73 function is missing. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_leave_balance_rows(bigint,integer,uuid,uuid,uuid)') is null or to_regprocedure('wfo.fn_leave_employee_country(bigint,uuid)') is null then raise exception 'RPT_ATTENDANCE_DRIFT: file 64 helpers are missing. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_attendance(jsonb)') is not null or to_regprocedure('wfo.fn_rpt_attendance_core(bigint,text,uuid,jsonb)') is not null
     or to_regprocedure('wfo.fn_rpt_working_days(bigint,uuid,date,date)') is not null or to_regprocedure('wfo.fn_rpt_att_per(bigint,text,uuid,jsonb,date,date)') is not null or to_regprocedure('wfo.fn_rpt_att_agg(bigint,text,uuid,jsonb,date,date)') is not null then
    raise exception 'RPT_ATTENDANCE_DRIFT: one of the functions already exists. Nothing was changed.'; end if;
  if to_regclass('wfo.wfo_holiday_calendar') is null or to_regclass('wfo.wfo_holiday') is null or to_regclass('wfo.wfo_leave_request') is null or to_regclass('wfo.wfo_leave_type') is null
     or to_regclass('wfo.wfo_timesheet') is null or to_regclass('wfo.wfo_timesheet_entry') is null or to_regclass('wfo.wfo_department') is null then
    raise exception 'RPT_ATTENDANCE_DRIFT: a table is missing. Nothing was changed.'; end if;
end $preflight$;

create function wfo.fn_rpt_working_days(p_org bigint, p_calendar uuid, p_from date, p_to date) returns integer
language sql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  select count(*)::integer
    from generate_series(p_from, p_to, interval '1 day') g (d)
   where not (extract(isodow from g.d)::smallint = any (coalesce((select c.weekend_days from wfo.wfo_holiday_calendar c where c.organization_id = p_org and c.holiday_calendar_id = p_calendar), array[6, 7]::smallint[])))
     and not exists (select 1 from wfo.wfo_holiday h where h.organization_id = p_org and h.holiday_calendar_id = p_calendar and h.holiday_date = g.d::date and h.is_active and not h.is_optional)
$f$;

create function wfo.fn_rpt_att_per(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb, p_from date, p_to date)
returns table (employee_id uuid, work_days integer, leave_days numeric, requests integer, worked_days integer, hours numeric)
language sql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  with c as (
    select e.employee_id as eid, greatest(p_from, coalesce(e.hire_date, p_from)) as wf, least(p_to, coalesce(e.last_working_date, p_to)) as wt,
           (select cc.holiday_calendar_id from wfo.wfo_holiday_calendar cc
             where cc.organization_id = p_org and cc.is_active and (cc.country_id = wfo.fn_leave_employee_country(p_org, e.employee_id) or cc.country_id is null)
             order by (cc.country_id is not null) desc limit 1) as cal
      from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp
      join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org
     where (e.hire_date is null or e.hire_date <= p_to)
       and ((e.last_working_date is null and e.employment_status = any (wfo.fn_rpt_current_statuses())) or e.last_working_date >= p_from)),
  c2 as (select * from c where c.wf <= c.wt)
  select c2.eid, wfo.fn_rpt_working_days(p_org, c2.cal, c2.wf, c2.wt),
         coalesce((select sum(case when r.start_date >= p_from and r.end_date <= p_to then r.days
                                   else wfo.fn_rpt_working_days(p_org, r.holiday_calendar_id, greatest(r.start_date, p_from), least(r.end_date, p_to)) end)
                     from wfo.wfo_leave_request r
                    where r.organization_id = p_org and r.employee_id = c2.eid and r.status = 'approved' and r.start_date <= p_to and r.end_date >= p_from), 0),
         (select count(*)::integer from wfo.wfo_leave_request r where r.organization_id = p_org and r.employee_id = c2.eid and r.status = 'approved' and r.start_date between p_from and p_to),
         (select count(distinct te.work_date)::integer from wfo.wfo_timesheet_entry te join wfo.wfo_timesheet t on t.timesheet_id = te.timesheet_id and t.organization_id = p_org
           where te.organization_id = p_org and te.employee_id = c2.eid and t.status = 'approved' and te.row_kind in ('project', 'internal', 'training', 'bench', 'other') and te.work_date between c2.wf and c2.wt),
         (select coalesce(sum(te.hours), 0) from wfo.wfo_timesheet_entry te join wfo.wfo_timesheet t on t.timesheet_id = te.timesheet_id and t.organization_id = p_org
           where te.organization_id = p_org and te.employee_id = c2.eid and t.status = 'approved' and te.row_kind in ('project', 'internal', 'training', 'bench', 'other') and te.work_date between c2.wf and c2.wt)
    from c2
$f$;

create function wfo.fn_rpt_att_agg(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb, p_from date, p_to date)
returns table (n_emps integer, leave_days numeric, requests integer, work_days bigint, worked_days bigint, ts_hours numeric, ts_emps integer)
language sql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  select count(*)::integer, coalesce(sum(x.leave_days), 0), coalesce(sum(x.requests), 0)::integer, coalesce(sum(x.work_days), 0)::bigint,
         coalesce(sum(least(x.worked_days, x.work_days)), 0)::bigint, coalesce(sum(x.hours), 0), (count(*) filter (where x.hours > 0))::integer
    from wfo.fn_rpt_att_per(p_org, p_scope, p_caller, p_filters, p_from, p_to) x
$f$;

revoke all on function wfo.fn_rpt_working_days(bigint, uuid, date, date), wfo.fn_rpt_att_per(bigint, text, uuid, jsonb, date, date), wfo.fn_rpt_att_agg(bigint, text, uuid, jsonb, date, date) from public, anon, authenticated;

create function wfo.fn_rpt_attendance_core(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb) returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare
  v_p record; v_today date; v_from date; v_to date; v_pfrom date; v_pto date; v_a record; v_pa record; v_m record;
  v_pending integer; v_onleave integer; v_liab numeric; v_bal jsonb; v_kpis jsonb; v_charts jsonb := '[]'::jsonb;
  v_trend jsonb := '[]'::jsonb; v_ms date; v_pt date; v_pts jsonb; v_g jsonb; v_miss integer; v_of integer; v_rows jsonb; v_n integer; i integer;
begin
  select * into v_p from wfo.fn_rpt_period(p_filters);
  v_from := v_p.d_from; v_to := v_p.d_to; v_pfrom := v_p.p_from; v_pto := v_p.p_to;
  v_today := wfo.fn_timesheet_local_date(p_org, now());
  select * into v_a from wfo.fn_rpt_att_agg(p_org, p_scope, p_caller, p_filters, v_from, v_to);
  select * into v_pa from wfo.fn_rpt_att_agg(p_org, p_scope, p_caller, p_filters, v_pfrom, v_pto);

  select count(*) into v_pending from wfo.wfo_leave_request r join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp on pp.employee_id = r.employee_id
   where r.organization_id = p_org and r.status = 'pending';
  select count(distinct r.employee_id) into v_onleave
    from wfo.wfo_leave_request r
    join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp on pp.employee_id = r.employee_id
    join wfo.wfo_employee e on e.employee_id = r.employee_id and e.organization_id = p_org
   where r.organization_id = p_org and r.status = 'approved' and v_today between r.start_date and r.end_date
     and wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_today);
  -- Leave liability: positive balance rows of the current leave year (file 64's function covers active, on-leave and on-notice people). v_bal = each person's net balance, for the table.
  select coalesce(sum(x.pos), 0), coalesce(jsonb_object_agg(x.eid::text, x.bal), '{}'::jsonb) into v_liab, v_bal
    from (select b.employee_id as eid, sum(b.balance) as bal, sum(greatest(b.balance, 0)) as pos
            from wfo.fn_leave_balance_rows(p_org, extract(year from v_today)::integer, null, null, null) b
            join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp on pp.employee_id = b.employee_id
           group by 1) x;

  v_kpis := jsonb_build_array(
    wfo.fn_rpt_kpi('absence_rate', 'Absence rate', case when v_a.work_days > 0 then round(v_a.leave_days / v_a.work_days * 100, 1) end, 'percent',
                   case when v_pa.work_days > 0 then round(v_pa.leave_days / v_pa.work_days * 100, 1) end, 'Approved leave days divided by working days of all employees.', null, 'ATTENDANCE'),
    wfo.fn_rpt_kpi('absence_frequency', 'Absence frequency', case when v_a.n_emps > 0 then round(v_a.requests::numeric / v_a.n_emps, 2) end, 'ratio',
                   case when v_pa.n_emps > 0 then round(v_pa.requests::numeric / v_pa.n_emps, 2) end, 'Approved leave requests that started in the period, per employee.', null, 'ATTENDANCE'),
    wfo.fn_rpt_kpi('avg_days_absent', 'Average days absent', case when v_a.n_emps > 0 then round(v_a.leave_days / v_a.n_emps, 1) end, 'days',
                   case when v_pa.n_emps > 0 then round(v_pa.leave_days / v_pa.n_emps, 1) end, 'Approved leave days per employee in the period (half day = 0.5).', null, 'ATTENDANCE'),
    wfo.fn_rpt_kpi('pending_requests', 'Pending leave requests', v_pending, 'count', null, 'Waiting for a decision now.', null, 'ATTENDANCE'),
    wfo.fn_rpt_kpi('leave_liability', 'Leave liability', round(v_liab, 1), 'days', null, 'Positive leave balances of the current leave year, in days.', null, 'ATTENDANCE'),
    wfo.fn_rpt_kpi('on_leave_today', 'On leave today', v_onleave, 'count', null, 'Approved leave covering today.', null, 'ATTENDANCE'),
    wfo.fn_rpt_kpi('attendance_rate', 'Attendance rate', case when v_a.worked_days > 0 and v_a.work_days > 0 then round(v_a.worked_days::numeric / v_a.work_days * 100, 1) end, 'percent',
                   case when v_pa.worked_days > 0 and v_pa.work_days > 0 then round(v_pa.worked_days::numeric / v_pa.work_days * 100, 1) end,
                   'Approved timesheet days against working days (interim definition: there is no work schedule yet). Empty when there is no approved timesheet.', null, 'ATTENDANCE'),
    wfo.fn_rpt_kpi('hours_per_employee', 'Hours per employee', case when v_a.ts_emps > 0 then round(v_a.ts_hours / v_a.ts_emps, 1) end, 'hours',
                   case when v_pa.ts_emps > 0 then round(v_pa.ts_hours / v_pa.ts_emps, 1) end, 'Hours in approved timesheets, per employee who has any.', null, 'ATTENDANCE'),
    wfo.fn_rpt_kpi('overtime_rate', 'Overtime', null, 'percent', null, null, 'No standard working hours are defined, so overtime cannot be measured.', 'ATTENDANCE'));

  -- absence_trend: the absence rate of each of the 12 months ending with the month of d_to
  for i in reverse 11..0 loop
    v_ms := (date_trunc('month', v_to) - make_interval(months => i))::date;
    v_pt := least((v_ms + interval '1 month')::date - 1, v_to);
    select * into v_m from wfo.fn_rpt_att_agg(p_org, p_scope, p_caller, p_filters, v_ms, v_pt);
    v_trend := v_trend || jsonb_build_array(jsonb_build_object('label', to_char(v_ms, 'Mon YYYY'), 'key', v_ms::text, 'value', case when v_m.work_days > 0 then round(v_m.leave_days / v_m.work_days * 100, 1) else 0 end, 'extra', v_m.leave_days));
  end loop;
  v_charts := v_charts || wfo.fn_rpt_chart('absence_trend', 'Absence rate by month', 'line', 'percent', jsonb_build_array(jsonb_build_object('name', 'Absence rate', 'points', v_trend)), null, null, null, 0, null,
                                           'Approved leave days divided by working days, month by month. The tooltip number is the leave days.');

  -- leave_by_type: approved leave days of the period by leave type (a request that straddles the period counts only its working days inside it)
  select count(*) filter (where r.leave_type_id is null), count(*) into v_miss, v_of
    from wfo.wfo_leave_request r join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp on pp.employee_id = r.employee_id
   where r.organization_id = p_org and r.status = 'approved' and r.start_date <= v_to and r.end_date >= v_from;
  select coalesce(jsonb_agg(jsonb_build_object('label', t.leave_type_name, 'key', t.leave_type_id::text, 'value', x.days, 'people', x.ppl) order by x.days desc, t.leave_type_name), '[]'::jsonb) into v_pts
    from (select r.leave_type_id, sum(case when r.start_date >= v_from and r.end_date <= v_to then r.days
                                          else wfo.fn_rpt_working_days(p_org, r.holiday_calendar_id, greatest(r.start_date, v_from), least(r.end_date, v_to)) end) as days,
                 count(distinct r.employee_id) as ppl
            from wfo.wfo_leave_request r join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp on pp.employee_id = r.employee_id
           where r.organization_id = p_org and r.status = 'approved' and r.start_date <= v_to and r.end_date >= v_from and r.leave_type_id is not null group by 1) x
    join wfo.wfo_leave_type t on t.leave_type_id = x.leave_type_id and t.organization_id = p_org;
  v_g := wfo.fn_rpt_group_people(v_pts, 5);
  v_charts := v_charts || wfo.fn_rpt_chart('leave_by_type', 'Leave taken by type', case when jsonb_array_length(v_g -> 'points') <= 6 then 'donut' else 'bars' end, 'days',
                                           jsonb_build_array(jsonb_build_object('name', 'Leave days', 'points', v_g -> 'points')), 'leave type', v_miss, v_of, (v_g ->> 'suppressed')::integer);

  -- leave_reasons: approved requests of the period by normalised reason; the numbers are requests; the top 8
  select count(*) filter (where nullif(btrim(r.reason), '') is null), count(*) into v_miss, v_of
    from wfo.wfo_leave_request r join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp on pp.employee_id = r.employee_id
   where r.organization_id = p_org and r.status = 'approved' and r.start_date between v_from and v_to;
  select coalesce(jsonb_agg(jsonb_build_object('label', upper(left(x.norm, 1)) || substr(x.norm, 2), 'key', x.norm, 'value', x.rq, 'people', x.ppl) order by x.rq desc, x.norm), '[]'::jsonb) into v_pts
    from (select n.norm, count(*) as rq, count(distinct n.eid) as ppl
            from (select r.employee_id as eid, lower(btrim(regexp_replace(r.reason, '\s+', ' ', 'g'), E' .,;:!?-\n\t')) as norm
                    from wfo.wfo_leave_request r join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp on pp.employee_id = r.employee_id
                   where r.organization_id = p_org and r.status = 'approved' and r.start_date between v_from and v_to) n
           where n.norm <> '' group by 1) x;
  v_g := wfo.fn_rpt_group_people(v_pts, 5);
  select coalesce(jsonb_agg(q.j order by q.ord), '[]'::jsonb) into v_pts from jsonb_array_elements(v_g -> 'points') with ordinality q (j, ord) where q.ord <= 8 or q.j ->> 'label' = 'Other';
  v_charts := v_charts || wfo.fn_rpt_chart('leave_reasons', 'Top leave reasons', 'bars', 'count', jsonb_build_array(jsonb_build_object('name', 'Requests', 'points', v_pts)), 'reason', v_miss, v_of, (v_g ->> 'suppressed')::integer, null,
                                           'Approved requests that started in the period, by the reason typed on the request (lower-cased, punctuation removed). Reasons given by fewer than 5 people are merged into Other.');

  -- pending_by_type: requests waiting now, by leave type
  select count(*) filter (where r.leave_type_id is null), count(*) into v_miss, v_of
    from wfo.wfo_leave_request r join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp on pp.employee_id = r.employee_id
   where r.organization_id = p_org and r.status = 'pending';
  select coalesce(jsonb_agg(jsonb_build_object('label', t.leave_type_name, 'key', t.leave_type_id::text, 'value', x.rq, 'people', x.ppl) order by x.rq desc, t.leave_type_name), '[]'::jsonb) into v_pts
    from (select r.leave_type_id, count(*) as rq, count(distinct r.employee_id) as ppl
            from wfo.wfo_leave_request r join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp on pp.employee_id = r.employee_id
           where r.organization_id = p_org and r.status = 'pending' and r.leave_type_id is not null group by 1) x
    join wfo.wfo_leave_type t on t.leave_type_id = x.leave_type_id and t.organization_id = p_org;
  v_g := wfo.fn_rpt_group_people(v_pts, 5);
  v_charts := v_charts || wfo.fn_rpt_chart('pending_by_type', 'Pending requests by leave type', 'bars', 'count', jsonb_build_array(jsonb_build_object('name', 'Pending requests', 'points', v_g -> 'points')),
                                           'leave type', v_miss, v_of, (v_g ->> 'suppressed')::integer);

  -- Table: one row per employee of the period.
  select count(*) into v_n from wfo.fn_rpt_att_per(p_org, p_scope, p_caller, p_filters, v_from, v_to);
  select coalesce(jsonb_agg(r.j order by r.ld desc, r.ln, r.fnm, r.num), '[]'::jsonb) into v_rows
    from (select a.leave_days as ld, e.last_name as ln, e.first_name as fnm, e.employee_number as num,
                 jsonb_build_object('employee_id', e.employee_id, 'employee_number', e.employee_number, 'name', btrim(e.first_name || ' ' || e.last_name), 'department', d.department_name,
                                    'leave_requests', a.requests, 'leave_days', a.leave_days, 'working_days', a.work_days,
                                    'pending_requests', (select count(*) from wfo.wfo_leave_request r2 where r2.organization_id = p_org and r2.employee_id = e.employee_id and r2.status = 'pending'),
                                    'leave_balance', (v_bal ->> e.employee_id::text)::numeric) as j
            from wfo.fn_rpt_att_per(p_org, p_scope, p_caller, p_filters, v_from, v_to) a
            join wfo.wfo_employee e on e.employee_id = a.employee_id and e.organization_id = p_org
            left join wfo.wfo_department d on d.department_id = e.department_id and d.organization_id = p_org
           order by a.leave_days desc, e.last_name, e.first_name, e.employee_number limit 2000) r;

  return jsonb_build_object('code', 'ATTENDANCE', 'scope', p_scope, 'period', jsonb_build_object('from', v_from, 'to', v_to), 'kpis', v_kpis, 'charts', v_charts,
    'table', jsonb_build_object('columns', jsonb_build_array(
        jsonb_build_object('key', 'employee_number', 'label', 'Employee number', 'type', 'text'), jsonb_build_object('key', 'name', 'label', 'Name', 'type', 'text'),
        jsonb_build_object('key', 'department', 'label', 'Department', 'type', 'text'), jsonb_build_object('key', 'leave_requests', 'label', 'Approved requests', 'type', 'number'),
        jsonb_build_object('key', 'leave_days', 'label', 'Leave days', 'type', 'number'), jsonb_build_object('key', 'working_days', 'label', 'Working days', 'type', 'number'),
        jsonb_build_object('key', 'pending_requests', 'label', 'Pending requests', 'type', 'number'), jsonb_build_object('key', 'leave_balance', 'label', 'Leave balance (days)', 'type', 'number')),
      'rows', v_rows, 'truncated', v_n > 2000),
    'unavailable', jsonb_build_array(
      jsonb_build_object('label', 'Overtime', 'reason', 'No standard working hours are defined, so overtime cannot be measured.'),
      jsonb_build_object('label', 'Attendance against a work schedule', 'reason', 'There is no work-schedule table; the attendance rate compares approved timesheet days with working days instead.')));
end
$f$;

create function wfo.fn_rpt_attendance(p_filters jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare b record;
begin
  select * into b from wfo.fn_rpt_begin('ATTENDANCE');
  return wfo.fn_rpt_attendance_core(b.org, b.scope, b.caller_employee_id, p_filters);
end
$f$;

revoke all on function wfo.fn_rpt_attendance_core(bigint, text, uuid, jsonb) from public, anon, authenticated;
revoke all on function wfo.fn_rpt_attendance(jsonb) from public, anon;
grant execute on function wfo.fn_rpt_attendance(jsonb) to authenticated, service_role;

do $postcheck$
declare v_sig text;
begin
  if has_function_privilege('anon', 'wfo.fn_rpt_attendance(jsonb)', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_rpt_attendance(jsonb)', 'execute') then
    raise exception 'RPT_ATTENDANCE_POSTCHECK: the public function does not have the intended ACL. Rolling back.'; end if;
  foreach v_sig in array array['wfo.fn_rpt_attendance_core(bigint,text,uuid,jsonb)', 'wfo.fn_rpt_working_days(bigint,uuid,date,date)', 'wfo.fn_rpt_att_per(bigint,text,uuid,jsonb,date,date)', 'wfo.fn_rpt_att_agg(bigint,text,uuid,jsonb,date,date)'] loop
    if has_function_privilege('anon', v_sig, 'execute') or has_function_privilege('authenticated', v_sig, 'execute') then raise exception 'RPT_ATTENDANCE_POSTCHECK: % is callable by users. Rolling back.', v_sig; end if;
  end loop;
  if (select count(*) from pg_proc where oid in ('wfo.fn_rpt_attendance(jsonb)'::regprocedure, 'wfo.fn_rpt_attendance_core(bigint,text,uuid,jsonb)'::regprocedure, 'wfo.fn_rpt_working_days(bigint,uuid,date,date)'::regprocedure,
        'wfo.fn_rpt_att_per(bigint,text,uuid,jsonb,date,date)'::regprocedure, 'wfo.fn_rpt_att_agg(bigint,text,uuid,jsonb,date,date)'::regprocedure) and prosecdef and provolatile = 's') <> 5 then
    raise exception 'RPT_ATTENDANCE_POSTCHECK: a function is not security definer and stable. Rolling back.'; end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112288000', 'wfo_rpt_attendance');
commit;
