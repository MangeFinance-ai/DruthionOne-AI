-- PROPOSED -- NOT APPLIED. Round 5 (file 74): the Headcount report (docs/WFO-REPORTS.md). Records itself in supabase_migrations.schema_migrations as 20261112286000 (name wfo_rpt_headcount). Apply after file 73 (ledger 20261112285000).
-- Return shape: Report in src/features/wfo/contracts/reports.contracts.ts, code HEADCOUNT.
--   wfo.fn_rpt_headcount_core(p_org, p_scope, p_caller, p_filters)   STABLE, no privilege check, internal (revoked from users). The dashboard (file 81) calls this too, so a tile and its report cannot disagree.
--   wfo.fn_rpt_headcount(p_filters default '{}')                     VOLATILE (the only report function that writes): fn_rpt_begin('HEADCOUNT'), wfo.fn_rpt_snapshot_ensure(org), then the core.
--   wfo.fn_rpt_snapshot_ensure(p_org)                                 INTERNAL. When no snapshot rows exist for the month that just closed, writes them (insert ... on conflict do nothing): one row per department and legal entity with the head count at the
--                                                                     close of the last day of that month, and the hires and exits inside it. Frozen from then on. Writes nothing into the report; the trend reads it back for closed months.
-- KPIs (keys): total_employees, active, on_leave_today, new_hires, exits, growth, manager_ratio, span_of_control, avg_tenure.   Charts (ids): by_department, by_status, by_type, by_location, tenure_bands, headcount_trend, hires_exits.
-- Definitions: docs/WFO-REPORTS.md section 4 and the header of file 73 (a head count is taken at the CLOSE of a date, a missing hire date counts as "hired before" and is reported in "missing"). The period is d_from..d_to (default the 12 months ending today);
--   the head count of the report is the head count at d_to; "start" is the close of the day before d_from; the previous period is the same number of days ending the day before d_from.
--   active = of those, status active (status is only known as of today, so for a past period this is "of those still on the books, the ones active today"); on leave today = approved leave covering today (people working today).
--   Average tenure = years from hire date to the end of the period (people with a hire date). Manager-to-employee ratio = employees / distinct managers; span of control = employees that have a manager / distinct managers.
--   Trend: 12 month-ends ending with the month of d_to; closed months come from the snapshot when it exists (ORG scope, no location filter: the snapshot has no location), otherwise from hire and last working dates.
-- Groups under 5 people: fn_rpt_group (merged into Other, hidden if Other is under 5, "suppressed" counts the people). Every by-field chart returns missing {count, of, field}.
-- Table: employees working at d_to, capped at 2000 rows (truncated = true when more).
-- Errors as file 73: 28000, 42501, 22023.
begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112286000') then raise exception 'RPT_HEADCOUNT_DRIFT: ledger row 20261112286000 already exists; this file is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') then raise exception 'RPT_HEADCOUNT_DRIFT: file 73 (ledger 20261112285000) is not applied; apply it first. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_begin(text)') is null or to_regprocedure('wfo.fn_rpt_people(bigint,text,uuid,jsonb)') is null or to_regprocedure('wfo.fn_rpt_period(jsonb)') is null or to_regprocedure('wfo.fn_rpt_group(jsonb,integer)') is null
     or to_regprocedure('wfo.fn_rpt_working_at(date,date,text,date)') is null or to_regprocedure('wfo.fn_rpt_kpi(text,text,numeric,text,numeric,text,text,text)') is null
     or to_regprocedure('wfo.fn_rpt_chart(text,text,text,text,jsonb,text,integer,integer,integer,text,text)') is null or to_regclass('wfo.wfo_headcount_snapshot') is null then
    raise exception 'RPT_HEADCOUNT_DRIFT: a file 73 object is missing. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_headcount(jsonb)') is not null or to_regprocedure('wfo.fn_rpt_headcount_core(bigint,text,uuid,jsonb)') is not null or to_regprocedure('wfo.fn_rpt_snapshot_ensure(bigint)') is not null then
    raise exception 'RPT_HEADCOUNT_DRIFT: one of the functions already exists. Nothing was changed.'; end if;
  if to_regclass('wfo.wfo_job') is null or to_regclass('wfo.wfo_department') is null or to_regclass('admin.organization_location') is null or to_regclass('wfo.wfo_leave_request') is null then
    raise exception 'RPT_HEADCOUNT_DRIFT: a table is missing. Nothing was changed.'; end if;
end $preflight$;

create function wfo.fn_rpt_snapshot_ensure(p_org bigint) returns void
language plpgsql volatile security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_today date; v_ms date; v_me date;
begin
  v_today := wfo.fn_timesheet_local_date(p_org, now());
  v_ms := (date_trunc('month', v_today) - interval '1 month')::date;   -- the month that just closed
  v_me := date_trunc('month', v_today)::date - 1;                      -- its last day
  if exists (select 1 from wfo.wfo_headcount_snapshot s where s.organization_id = p_org and s.snapshot_month = v_ms) then return; end if;
  insert into wfo.wfo_headcount_snapshot (organization_id, snapshot_month, department_id, legal_entity_id, headcount, hires, exits)
  select p_org, v_ms, e.department_id, e.legal_entity_uuid,
         count(*) filter (where wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_me)),
         count(*) filter (where e.hire_date between v_ms and v_me and e.employment_status <> 'prospective'),
         count(*) filter (where e.last_working_date between v_ms and v_me)
    from wfo.wfo_employee e
   where e.organization_id = p_org
   group by e.department_id, e.legal_entity_uuid
  having count(*) filter (where wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_me)
                             or e.hire_date between v_ms and v_me or e.last_working_date between v_ms and v_me) > 0
  on conflict on constraint wfo_headcount_snapshot_key do nothing;
end
$f$;

create function wfo.fn_rpt_headcount_core(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb) returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare
  v_p record; v_today date; v_from date; v_to date; v_pfrom date; v_pto date;
  v_le uuid := wfo.fn_rpt_filter_uuid(p_filters, 'legal_entity_id'); v_dep uuid := wfo.fn_rpt_filter_uuid(p_filters, 'department_id'); v_loc uuid := wfo.fn_rpt_filter_uuid(p_filters, 'work_location_id');
  v_hc_end integer; v_hc_start integer; v_hc_pstart integer; v_active integer; v_hires integer; v_phires integer; v_exits integer; v_pexits integer;
  v_mgr integer; v_wmgr integer; v_pmgr integer; v_pwmgr integer; v_ten numeric; v_pten numeric;
  v_miss_dep integer; v_miss_type integer; v_miss_loc integer; v_miss_hire integer; v_onleave integer;
  v_growth numeric; v_pgrowth numeric; v_pts jsonb; v_g jsonb; v_kpis jsonb; v_charts jsonb := '[]'::jsonb; v_snap_ok boolean;
  v_trend jsonb; v_hires_s jsonb; v_exits_s jsonb; v_rows jsonb;
begin
  select * into v_p from wfo.fn_rpt_period(p_filters);
  v_from := v_p.d_from; v_to := v_p.d_to; v_pfrom := v_p.p_from; v_pto := v_p.p_to;
  v_today := wfo.fn_timesheet_local_date(p_org, now());

  select count(*) filter (where s.w_end), count(*) filter (where s.w_start), count(*) filter (where s.w_pstart),
         count(*) filter (where s.w_end and s.employment_status = 'active'),
         count(*) filter (where s.hire_date between v_from and v_to and s.employment_status <> 'prospective'), count(*) filter (where s.hire_date between v_pfrom and v_pto and s.employment_status <> 'prospective'),
         count(*) filter (where s.last_working_date between v_from and v_to), count(*) filter (where s.last_working_date between v_pfrom and v_pto),
         count(distinct s.manager_employee_id) filter (where s.w_end), count(*) filter (where s.w_end and s.manager_employee_id is not null),
         count(distinct s.manager_employee_id) filter (where s.w_start), count(*) filter (where s.w_start and s.manager_employee_id is not null),
         avg((v_to - s.hire_date) / 365.25) filter (where s.w_end and s.hire_date is not null), avg((v_pto - s.hire_date) / 365.25) filter (where s.w_start and s.hire_date is not null),
         count(*) filter (where s.w_end and s.department_id is null), count(*) filter (where s.w_end and s.employment_type is null),
         count(*) filter (where s.w_end and s.work_location_id is null), count(*) filter (where s.w_end and s.hire_date is null)
    into v_hc_end, v_hc_start, v_hc_pstart, v_active, v_hires, v_phires, v_exits, v_pexits, v_mgr, v_wmgr, v_pmgr, v_pwmgr, v_ten, v_pten, v_miss_dep, v_miss_type, v_miss_loc, v_miss_hire
    from (select e.hire_date, e.last_working_date, e.employment_status, e.manager_employee_id, e.department_id, e.employment_type, e.work_location_id,
                 wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_to) as w_end,
                 wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_from - 1) as w_start,
                 wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_pfrom - 1) as w_pstart
            from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp
            join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org) s;

  select count(distinct r.employee_id) into v_onleave
    from wfo.wfo_leave_request r
    join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp on pp.employee_id = r.employee_id
    join wfo.wfo_employee e on e.employee_id = r.employee_id and e.organization_id = p_org
   where r.organization_id = p_org and r.status = 'approved' and v_today between r.start_date and r.end_date
     and wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_today);

  v_growth := case when v_hc_start > 0 then round((v_hc_end - v_hc_start)::numeric / v_hc_start * 100, 1) end;
  v_pgrowth := case when v_hc_pstart > 0 then round((v_hc_start - v_hc_pstart)::numeric / v_hc_pstart * 100, 1) end;

  v_kpis := jsonb_build_array(
    wfo.fn_rpt_kpi('total_employees', 'Total employees', v_hc_end, 'count', v_hc_start, 'Head count at the close of the last day of the period.', null, 'HEADCOUNT'),
    wfo.fn_rpt_kpi('active', 'Active employees', v_active, 'count', null, 'Of those, the ones whose status is active today (leave and notice excluded).', null, 'HEADCOUNT'),
    wfo.fn_rpt_kpi('on_leave_today', 'On leave today', v_onleave, 'count', null, 'Approved leave covering today.', null, 'ATTENDANCE'),
    wfo.fn_rpt_kpi('new_hires', 'New hires', v_hires, 'count', v_phires, 'Hire date inside the period.', null, 'HEADCOUNT'),
    wfo.fn_rpt_kpi('exits', 'Exits', v_exits, 'count', v_pexits, 'Last working date inside the period.', null, 'ATTRITION'),
    wfo.fn_rpt_kpi('growth', 'Headcount growth', v_growth, 'percent', v_pgrowth, 'Change in head count over the period; empty when there was nobody at the start.', null, 'HEADCOUNT'),
    wfo.fn_rpt_kpi('manager_ratio', 'Employees per manager', case when v_mgr > 0 then round(v_hc_end::numeric / v_mgr, 2) end, 'ratio', case when v_pmgr > 0 then round(v_hc_start::numeric / v_pmgr, 2) end, 'Employees divided by the distinct people they report to.', null, 'HEADCOUNT'),
    wfo.fn_rpt_kpi('span_of_control', 'Span of control', case when v_mgr > 0 then round(v_wmgr::numeric / v_mgr, 2) end, 'ratio', case when v_pmgr > 0 then round(v_pwmgr::numeric / v_pmgr, 2) end, 'Average direct reports per manager.', null, 'HEADCOUNT'),
    wfo.fn_rpt_kpi('avg_tenure', 'Average tenure', round(v_ten, 1), 'years', round(v_pten, 1), 'Years from hire date to the end of the period, for people with a hire date.', null, 'HEADCOUNT'));

  -- by_department
  select coalesce(jsonb_agg(jsonb_build_object('label', x.nm, 'key', x.id::text, 'value', x.n) order by x.n desc, x.nm), '[]'::jsonb) into v_pts
    from (select d.department_id as id, d.department_name as nm, count(*) as n
            from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org
            join wfo.wfo_department d on d.department_id = e.department_id and d.organization_id = p_org
           where wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_to) group by 1, 2) x;
  v_g := wfo.fn_rpt_group(v_pts, 5);
  v_charts := v_charts || wfo.fn_rpt_chart('by_department', 'Headcount by department', 'bars', 'count', jsonb_build_array(jsonb_build_object('name', 'Employees', 'points', v_g -> 'points')),
                                           'department', v_miss_dep, v_hc_end, (v_g ->> 'suppressed')::integer, 'department_id');
  -- by_status
  select coalesce(jsonb_agg(jsonb_build_object('label', initcap(replace(x.st, '_', ' ')), 'key', x.st, 'value', x.n) order by x.n desc, x.st), '[]'::jsonb) into v_pts
    from (select e.employment_status as st, count(*) as n from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org
           where wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_to) group by 1) x;
  v_g := wfo.fn_rpt_group(v_pts, 5);
  v_charts := v_charts || wfo.fn_rpt_chart('by_status', 'Headcount by status', 'donut', 'count', jsonb_build_array(jsonb_build_object('name', 'Employees', 'points', v_g -> 'points')),
                                           'status', 0, v_hc_end, (v_g ->> 'suppressed')::integer);
  -- by_type (donut when 6 values or fewer, bars otherwise)
  select coalesce(jsonb_agg(jsonb_build_object('label', initcap(replace(x.ty, '_', ' ')), 'key', x.ty, 'value', x.n) order by x.n desc, x.ty), '[]'::jsonb) into v_pts
    from (select e.employment_type as ty, count(*) as n from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org
           where e.employment_type is not null and wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_to) group by 1) x;
  v_g := wfo.fn_rpt_group(v_pts, 5);
  v_charts := v_charts || wfo.fn_rpt_chart('by_type', 'Headcount by employment type', case when jsonb_array_length(v_g -> 'points') <= 6 then 'donut' else 'bars' end, 'count',
                                           jsonb_build_array(jsonb_build_object('name', 'Employees', 'points', v_g -> 'points')), 'employment type', v_miss_type, v_hc_end, (v_g ->> 'suppressed')::integer);
  -- by_location
  select coalesce(jsonb_agg(jsonb_build_object('label', x.nm, 'key', x.id::text, 'value', x.n) order by x.n desc, x.nm), '[]'::jsonb) into v_pts
    from (select l.id, l.location_name as nm, count(*) as n
            from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org
            join admin.organization_location l on l.id = e.work_location_id and l.organization_id = p_org
           where wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_to) group by 1, 2) x;
  v_g := wfo.fn_rpt_group(v_pts, 5);
  v_charts := v_charts || wfo.fn_rpt_chart('by_location', 'Headcount by work location', 'bars', 'count', jsonb_build_array(jsonb_build_object('name', 'Employees', 'points', v_g -> 'points')),
                                           'work location', v_miss_loc, v_hc_end, (v_g ->> 'suppressed')::integer, 'work_location_id');
  -- tenure_bands (fixed order; each band is a group, so small bands are merged like any other)
  select coalesce(jsonb_agg(jsonb_build_object('label', (array['Under 1 year', '1 to 2 years', '2 to 5 years', '5 to 10 years', '10 years or more'])[x.idx], 'key', x.idx::text, 'value', x.n) order by x.idx), '[]'::jsonb) into v_pts
    from (select case when t.yrs < 1 then 1 when t.yrs < 2 then 2 when t.yrs < 5 then 3 when t.yrs < 10 then 4 else 5 end as idx, count(*) as n
            from (select (v_to - e.hire_date) / 365.25 as yrs
                    from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org
                   where e.hire_date is not null and wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_to)) t group by 1) x;
  v_g := wfo.fn_rpt_group(v_pts, 5);
  v_charts := v_charts || wfo.fn_rpt_chart('tenure_bands', 'Tenure', 'columns', 'count', jsonb_build_array(jsonb_build_object('name', 'Employees', 'points', v_g -> 'points')),
                                           'hire date', v_miss_hire, v_hc_end, (v_g ->> 'suppressed')::integer);

  -- headcount_trend and hires_exits: the 12 month-ends ending with the month of d_to (the last point is d_to itself when the month is not over).
  -- Closed months come from the frozen snapshot when the caller sees the whole organization without a location filter (the snapshot has no location); every other point is derived from hire and last working dates.
  v_snap_ok := (p_scope = 'ORG' and v_loc is null);
  with m as (select (date_trunc('month', v_to) - make_interval(months => g))::date as ms from generate_series(11, 0, -1) g),
       mm as (select m.ms, least((m.ms + interval '1 month')::date - 1, v_to) as pt, to_char(m.ms, 'Mon YYYY') as lbl from m),
       emp as (select e.hire_date, e.last_working_date, e.employment_status from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org)
  select jsonb_agg(jsonb_build_object('label', t.lbl, 'key', t.ms::text, 'value', t.hc) order by t.ms),
         jsonb_agg(jsonb_build_object('label', t.lbl, 'key', t.ms::text, 'value', t.hi) order by t.ms),
         jsonb_agg(jsonb_build_object('label', t.lbl, 'key', t.ms::text, 'value', t.ex) order by t.ms)
    into v_trend, v_hires_s, v_exits_s
    from (select mm.ms, mm.lbl,
                 case when v_snap_ok and mm.ms < date_trunc('month', v_today)::date
                           and exists (select 1 from wfo.wfo_headcount_snapshot s where s.organization_id = p_org and s.snapshot_month = mm.ms)
                      then (select coalesce(sum(s.headcount), 0) from wfo.wfo_headcount_snapshot s where s.organization_id = p_org and s.snapshot_month = mm.ms
                               and (v_dep is null or s.department_id = v_dep) and (v_le is null or s.legal_entity_id = v_le))
                      else (select count(*) from emp where wfo.fn_rpt_working_at(emp.hire_date, emp.last_working_date, emp.employment_status, mm.pt)) end as hc,
                 (select count(*) from emp where emp.hire_date between mm.ms and mm.pt and emp.employment_status <> 'prospective') as hi,
                 (select count(*) from emp where emp.last_working_date between mm.ms and mm.pt) as ex
            from mm) t;
  v_charts := v_charts || wfo.fn_rpt_chart('headcount_trend', 'Headcount trend, 12 months', 'line', 'count', jsonb_build_array(jsonb_build_object('name', 'Employees', 'points', v_trend)), null, null, null, 0, null,
                                           'Head count at each month end. Closed months come from the stored month-end snapshot once it exists, otherwise from hire and last working dates.');
  v_charts := v_charts || wfo.fn_rpt_chart('hires_exits', 'Hires and exits by month', 'columns', 'count',
                                           jsonb_build_array(jsonb_build_object('name', 'Hires', 'points', v_hires_s), jsonb_build_object('name', 'Exits', 'points', v_exits_s)));

  -- Table: the employees behind the numbers (working at the end of the period), capped at 2000 rows.
  select coalesce(jsonb_agg(r.j order by r.ln, r.fnm, r.num), '[]'::jsonb) into v_rows
    from (select e.last_name as ln, e.first_name as fnm, e.employee_number as num,
                 jsonb_build_object('employee_id', e.employee_id, 'employee_number', e.employee_number, 'name', btrim(e.first_name || ' ' || e.last_name), 'department', d.department_name, 'job_title', coalesce(j.job_title, e.title),
                                    'employment_type', e.employment_type, 'status', e.employment_status, 'location', l.location_name, 'manager', btrim(mg.first_name || ' ' || mg.last_name), 'hire_date', e.hire_date,
                                    'tenure_years', case when e.hire_date is not null then round((v_to - e.hire_date) / 365.25, 1) end) as j
            from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp
            join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org
            left join wfo.wfo_department d on d.department_id = e.department_id and d.organization_id = p_org
            left join wfo.wfo_job j on j.job_id = e.job_id and j.organization_id = p_org
            left join admin.organization_location l on l.id = e.work_location_id and l.organization_id = p_org
            left join wfo.wfo_employee mg on mg.employee_id = e.manager_employee_id and mg.organization_id = p_org
           where wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_to)
           order by e.last_name, e.first_name, e.employee_number limit 2000) r;

  return jsonb_build_object('code', 'HEADCOUNT', 'scope', p_scope, 'period', jsonb_build_object('from', v_from, 'to', v_to), 'kpis', v_kpis, 'charts', v_charts,
    'table', jsonb_build_object('columns', jsonb_build_array(
        jsonb_build_object('key', 'employee_number', 'label', 'Employee number', 'type', 'text'), jsonb_build_object('key', 'name', 'label', 'Name', 'type', 'text'),
        jsonb_build_object('key', 'department', 'label', 'Department', 'type', 'text'), jsonb_build_object('key', 'job_title', 'label', 'Job title', 'type', 'text'),
        jsonb_build_object('key', 'employment_type', 'label', 'Employment type', 'type', 'text'), jsonb_build_object('key', 'status', 'label', 'Status', 'type', 'text'),
        jsonb_build_object('key', 'location', 'label', 'Work location', 'type', 'text'), jsonb_build_object('key', 'manager', 'label', 'Manager', 'type', 'text'),
        jsonb_build_object('key', 'hire_date', 'label', 'Hire date', 'type', 'date'), jsonb_build_object('key', 'tenure_years', 'label', 'Tenure (years)', 'type', 'number')),
      'rows', v_rows, 'truncated', v_hc_end > 2000),
    'unavailable', '[]'::jsonb);
end
$f$;

create function wfo.fn_rpt_headcount(p_filters jsonb default '{}'::jsonb) returns jsonb
language plpgsql volatile security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare b record;
begin
  select * into b from wfo.fn_rpt_begin('HEADCOUNT');
  perform wfo.fn_rpt_period(p_filters);   -- a malformed filter is refused (22023) before anything is written
  perform wfo.fn_rpt_snapshot_ensure(b.org);
  return wfo.fn_rpt_headcount_core(b.org, b.scope, b.caller_employee_id, p_filters);
end
$f$;

revoke all on function wfo.fn_rpt_snapshot_ensure(bigint), wfo.fn_rpt_headcount_core(bigint, text, uuid, jsonb) from public, anon, authenticated;
revoke all on function wfo.fn_rpt_headcount(jsonb) from public, anon;
grant execute on function wfo.fn_rpt_headcount(jsonb) to authenticated, service_role;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_rpt_headcount(jsonb)', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_rpt_headcount(jsonb)', 'execute')
     or has_function_privilege('anon', 'wfo.fn_rpt_headcount_core(bigint,text,uuid,jsonb)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_rpt_headcount_core(bigint,text,uuid,jsonb)', 'execute')
     or has_function_privilege('anon', 'wfo.fn_rpt_snapshot_ensure(bigint)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_rpt_snapshot_ensure(bigint)', 'execute') then
    raise exception 'RPT_HEADCOUNT_POSTCHECK: the functions do not have the intended ACL. Rolling back.';
  end if;
  if (select provolatile from pg_proc where oid = 'wfo.fn_rpt_headcount(jsonb)'::regprocedure) <> 'v' or (select provolatile from pg_proc where oid = 'wfo.fn_rpt_headcount_core(bigint,text,uuid,jsonb)'::regprocedure) <> 's' then
    raise exception 'RPT_HEADCOUNT_POSTCHECK: volatility is not as intended (public volatile, core stable). Rolling back.';
  end if;
  if (select count(*) from pg_proc where oid in ('wfo.fn_rpt_headcount(jsonb)'::regprocedure, 'wfo.fn_rpt_headcount_core(bigint,text,uuid,jsonb)'::regprocedure, 'wfo.fn_rpt_snapshot_ensure(bigint)'::regprocedure) and prosecdef) <> 3 then
    raise exception 'RPT_HEADCOUNT_POSTCHECK: a function is not security definer. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112286000', 'wfo_rpt_headcount');
commit;
