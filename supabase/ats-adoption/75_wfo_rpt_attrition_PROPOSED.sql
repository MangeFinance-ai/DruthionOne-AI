-- PROPOSED -- NOT APPLIED. Round 5 (file 75): the Attrition and retention report (docs/WFO-REPORTS.md). Records itself in supabase_migrations.schema_migrations as 20261112287000 (name wfo_rpt_attrition). Apply after file 73 (74 is not required).
-- Return shape: Report in src/features/wfo/contracts/reports.contracts.ts, code ATTRITION.
--   wfo.fn_rpt_attrition_core(p_org, p_scope, p_caller, p_filters)   STABLE, no privilege check, internal (revoked from users); the dashboard (file 81) calls it too.
--   wfo.fn_rpt_attrition(p_filters default '{}')                     STABLE, public: fn_rpt_begin('ATTRITION') then the core.
-- KPIs (keys): exits, attrition_rate, retention_rate, turnover_rate, avg_tenure_leavers, regrettable (unavailable).   Charts (ids): attrition_trend, attrition_by_department, exits_by_month.
-- Definitions (docs/WFO-REPORTS.md section 4; head count at the CLOSE of a date, see file 73): exit = last working date inside the period. Average headcount = (head count at the close of the day before the period + head count at the close of its last day) / 2.
--   Attrition rate = exits / average headcount x 100 (empty when the average is 0). Retention = 100 - attrition rate. Turnover rate = exits / average headcount (a ratio). Average tenure of leavers = years from hire date to last working date, leavers with a hire date.
--   Every KPI carries "previous": the same measure over the previous period of equal length.
--   attrition_trend = the monthly rate (exits in the month / average of the head count before and after the month), the 12 month-ends ending with the month of d_to. exits_by_month = the same months, counts.
--   attrition_by_department = exits in the period / average headcount of the department x 100. A department whose average head count is under 5 is merged into "Other" (its exits and head counts added; the rate is then the rate of the merged group); "Other" is hidden
--   when its average head count is under 5 too. "suppressed" = the average head count (people) of the merged or hidden groups. "missing" = leavers without a department.
-- Table: the leavers of the period, capped at 2000 rows (truncated = true when more).
-- NOT AVAILABLE (listed in "unavailable", never shown as 0): regrettable attrition, exit reasons, predicted attrition: nothing records them.
-- Errors as file 73: 28000, 42501, 22023.
begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112287000') then raise exception 'RPT_ATTRITION_DRIFT: ledger row 20261112287000 already exists; this file is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') then raise exception 'RPT_ATTRITION_DRIFT: file 73 (ledger 20261112285000) is not applied; apply it first. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_begin(text)') is null or to_regprocedure('wfo.fn_rpt_people(bigint,text,uuid,jsonb)') is null or to_regprocedure('wfo.fn_rpt_period(jsonb)') is null
     or to_regprocedure('wfo.fn_rpt_working_at(date,date,text,date)') is null or to_regprocedure('wfo.fn_rpt_kpi(text,text,numeric,text,numeric,text,text,text)') is null
     or to_regprocedure('wfo.fn_rpt_chart(text,text,text,text,jsonb,text,integer,integer,integer,text,text)') is null then
    raise exception 'RPT_ATTRITION_DRIFT: a file 73 function is missing. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_attrition(jsonb)') is not null or to_regprocedure('wfo.fn_rpt_attrition_core(bigint,text,uuid,jsonb)') is not null then raise exception 'RPT_ATTRITION_DRIFT: one of the functions already exists. Nothing was changed.'; end if;
  if to_regclass('wfo.wfo_department') is null or to_regclass('wfo.wfo_job') is null then raise exception 'RPT_ATTRITION_DRIFT: a table is missing. Nothing was changed.'; end if;
end $preflight$;

create function wfo.fn_rpt_attrition_core(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb) returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare
  v_p record; v_today date; v_from date; v_to date; v_pfrom date; v_pto date;
  v_hc_end integer; v_hc_start integer; v_hc_pstart integer; v_exits integer; v_pexits integer; v_ten numeric; v_pten numeric; v_miss_dep integer;
  v_avg numeric; v_pavg numeric; v_rate numeric; v_prate numeric; v_pts jsonb; v_small_hc numeric := 0; v_small_ex numeric := 0;
  v_trend jsonb; v_exits_s jsonb; v_rows jsonb; v_charts jsonb := '[]'::jsonb; v_kpis jsonb;
begin
  select * into v_p from wfo.fn_rpt_period(p_filters);
  v_from := v_p.d_from; v_to := v_p.d_to; v_pfrom := v_p.p_from; v_pto := v_p.p_to;
  v_today := wfo.fn_timesheet_local_date(p_org, now());

  select count(*) filter (where s.w_end), count(*) filter (where s.w_start), count(*) filter (where s.w_pstart),
         count(*) filter (where s.last_working_date between v_from and v_to), count(*) filter (where s.last_working_date between v_pfrom and v_pto),
         avg((s.last_working_date - s.hire_date) / 365.25) filter (where s.last_working_date between v_from and v_to and s.hire_date is not null),
         avg((s.last_working_date - s.hire_date) / 365.25) filter (where s.last_working_date between v_pfrom and v_pto and s.hire_date is not null),
         count(*) filter (where s.last_working_date between v_from and v_to and s.department_id is null)
    into v_hc_end, v_hc_start, v_hc_pstart, v_exits, v_pexits, v_ten, v_pten, v_miss_dep
    from (select e.hire_date, e.last_working_date, e.department_id,
                 wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_to) as w_end,
                 wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_from - 1) as w_start,
                 wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_pfrom - 1) as w_pstart
            from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp
            join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org) s;

  v_avg := (v_hc_start + v_hc_end) / 2.0;   -- previous period: its start is the close of the day before p_from, its end is the close of p_to = v_from - 1
  v_pavg := (v_hc_pstart + v_hc_start) / 2.0;
  v_rate := case when v_avg > 0 then round(v_exits / v_avg * 100, 1) end;
  v_prate := case when v_pavg > 0 then round(v_pexits / v_pavg * 100, 1) end;

  v_kpis := jsonb_build_array(
    wfo.fn_rpt_kpi('exits', 'Exits', v_exits, 'count', v_pexits, 'Last working date inside the period.', null, 'ATTRITION'),
    wfo.fn_rpt_kpi('attrition_rate', 'Attrition rate', v_rate, 'percent', v_prate, 'Exits divided by the average head count of the period; empty when nobody was employed.', null, 'ATTRITION'),
    wfo.fn_rpt_kpi('retention_rate', 'Retention rate', case when v_rate is not null then 100 - v_rate end, 'percent', case when v_prate is not null then 100 - v_prate end, '100 minus the attrition rate.', null, 'ATTRITION'),
    wfo.fn_rpt_kpi('turnover_rate', 'Turnover rate', case when v_avg > 0 then round(v_exits / v_avg, 2) end, 'ratio', case when v_pavg > 0 then round(v_pexits / v_pavg, 2) end, 'Exits divided by the average head count, as a ratio.', null, 'ATTRITION'),
    wfo.fn_rpt_kpi('avg_tenure_leavers', 'Average tenure of leavers', round(v_ten, 1), 'years', round(v_pten, 1), 'Years from hire date to last working date, leavers with a hire date.', null, 'ATTRITION'),
    wfo.fn_rpt_kpi('regrettable', 'Regrettable attrition', null, 'percent', null, null, 'Nothing records whether an exit was regrettable (no performance rating or exit classification is captured).', 'ATTRITION'));

  -- attrition_trend and exits_by_month: the 12 month-ends ending with the month of d_to.
  with m as (select (date_trunc('month', v_to) - make_interval(months => g))::date as ms from generate_series(11, 0, -1) g),
       mm as (select m.ms, least((m.ms + interval '1 month')::date - 1, v_to) as pt, to_char(m.ms, 'Mon YYYY') as lbl from m),
       emp as (select e.hire_date, e.last_working_date, e.employment_status from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org),
       t as (select mm.ms, mm.lbl,
                    (select count(*) from emp where emp.last_working_date between mm.ms and mm.pt) as ex,
                    ((select count(*) from emp where wfo.fn_rpt_working_at(emp.hire_date, emp.last_working_date, emp.employment_status, mm.ms - 1))
                     + (select count(*) from emp where wfo.fn_rpt_working_at(emp.hire_date, emp.last_working_date, emp.employment_status, mm.pt))) / 2.0 as avg_hc
               from mm)
  select jsonb_agg(jsonb_build_object('label', t.lbl, 'key', t.ms::text, 'value', case when t.avg_hc > 0 then round(t.ex / t.avg_hc * 100, 1) else 0 end, 'extra', t.ex) order by t.ms),
         jsonb_agg(jsonb_build_object('label', t.lbl, 'key', t.ms::text, 'value', t.ex) order by t.ms)
    into v_trend, v_exits_s from t;
  v_charts := v_charts || wfo.fn_rpt_chart('attrition_trend', 'Monthly attrition rate', 'line', 'percent', jsonb_build_array(jsonb_build_object('name', 'Attrition rate', 'points', v_trend)), null, null, null, 0, null,
                                           'Exits in the month divided by the average head count of the month. A month with nobody employed shows 0.');

  -- attrition_by_department
  select coalesce(jsonb_agg(jsonb_build_object('label', d2.nm, 'key', d2.id::text, 'value', round(d2.ex / d2.avg_hc * 100, 1), 'extra', d2.ex) order by d2.ex / d2.avg_hc desc, d2.nm) filter (where d2.avg_hc >= 5), '[]'::jsonb),
         coalesce(sum(d2.avg_hc) filter (where d2.avg_hc < 5), 0), coalesce(sum(d2.ex) filter (where d2.avg_hc < 5), 0)
    into v_pts, v_small_hc, v_small_ex
    from (select d.id, d.nm, (d.ws + d.we) / 2.0 as avg_hc, d.ex
            from (select dp.department_id as id, dp.department_name as nm,
                         count(*) filter (where wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_from - 1)) as ws,
                         count(*) filter (where wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, v_to)) as we,
                         count(*) filter (where e.last_working_date between v_from and v_to) as ex
                    from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp
                    join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org
                    join wfo.wfo_department dp on dp.department_id = e.department_id and dp.organization_id = p_org
                   group by 1, 2) d
           where d.ws + d.we > 0) d2;
  if v_small_hc >= 5 then
    v_pts := v_pts || jsonb_build_array(jsonb_build_object('label', 'Other', 'key', null, 'value', round(v_small_ex / v_small_hc * 100, 1), 'extra', v_small_ex));
  end if;
  v_charts := v_charts || wfo.fn_rpt_chart('attrition_by_department', 'Attrition rate by department', 'bars', 'percent', jsonb_build_array(jsonb_build_object('name', 'Attrition rate', 'points', v_pts)),
                                           'department', v_miss_dep, v_exits, round(v_small_hc)::integer, 'department_id',
                                           'Departments with an average head count under 5 are merged into Other (hidden if Other is under 5 too).');
  v_charts := v_charts || wfo.fn_rpt_chart('exits_by_month', 'Exits by month', 'columns', 'count', jsonb_build_array(jsonb_build_object('name', 'Exits', 'points', v_exits_s)));

  -- Table: the leavers of the period.
  select coalesce(jsonb_agg(r.j order by r.lwd desc, r.ln, r.fnm), '[]'::jsonb) into v_rows
    from (select e.last_working_date as lwd, e.last_name as ln, e.first_name as fnm,
                 jsonb_build_object('employee_id', e.employee_id, 'employee_number', e.employee_number, 'name', btrim(e.first_name || ' ' || e.last_name), 'department', d.department_name, 'job_title', coalesce(j.job_title, e.title),
                                    'employment_type', e.employment_type, 'hire_date', e.hire_date, 'last_working_date', e.last_working_date,
                                    'tenure_years', case when e.hire_date is not null then round((e.last_working_date - e.hire_date) / 365.25, 1) end, 'manager', btrim(mg.first_name || ' ' || mg.last_name)) as j
            from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) pp
            join wfo.wfo_employee e on e.employee_id = pp.employee_id and e.organization_id = p_org
            left join wfo.wfo_department d on d.department_id = e.department_id and d.organization_id = p_org
            left join wfo.wfo_job j on j.job_id = e.job_id and j.organization_id = p_org
            left join wfo.wfo_employee mg on mg.employee_id = e.manager_employee_id and mg.organization_id = p_org
           where e.last_working_date between v_from and v_to
           order by e.last_working_date desc, e.last_name, e.first_name limit 2000) r;

  return jsonb_build_object('code', 'ATTRITION', 'scope', p_scope, 'period', jsonb_build_object('from', v_from, 'to', v_to), 'kpis', v_kpis, 'charts', v_charts,
    'table', jsonb_build_object('columns', jsonb_build_array(
        jsonb_build_object('key', 'employee_number', 'label', 'Employee number', 'type', 'text'), jsonb_build_object('key', 'name', 'label', 'Name', 'type', 'text'),
        jsonb_build_object('key', 'department', 'label', 'Department', 'type', 'text'), jsonb_build_object('key', 'job_title', 'label', 'Job title', 'type', 'text'),
        jsonb_build_object('key', 'employment_type', 'label', 'Employment type', 'type', 'text'), jsonb_build_object('key', 'hire_date', 'label', 'Hire date', 'type', 'date'),
        jsonb_build_object('key', 'last_working_date', 'label', 'Last working date', 'type', 'date'), jsonb_build_object('key', 'tenure_years', 'label', 'Tenure (years)', 'type', 'number'),
        jsonb_build_object('key', 'manager', 'label', 'Manager', 'type', 'text')),
      'rows', v_rows, 'truncated', v_exits > 2000),
    'unavailable', jsonb_build_array(
      jsonb_build_object('label', 'Regrettable attrition', 'reason', 'Nothing records whether an exit was regrettable (no performance rating or exit classification is captured).'),
      jsonb_build_object('label', 'Exit reasons', 'reason', 'No reason is recorded when someone leaves.'),
      jsonb_build_object('label', 'Predicted attrition', 'reason', 'Needs performance and engagement data that is not captured.')));
end
$f$;

create function wfo.fn_rpt_attrition(p_filters jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare b record;
begin
  select * into b from wfo.fn_rpt_begin('ATTRITION');
  return wfo.fn_rpt_attrition_core(b.org, b.scope, b.caller_employee_id, p_filters);
end
$f$;

revoke all on function wfo.fn_rpt_attrition_core(bigint, text, uuid, jsonb) from public, anon, authenticated;
revoke all on function wfo.fn_rpt_attrition(jsonb) from public, anon;
grant execute on function wfo.fn_rpt_attrition(jsonb) to authenticated, service_role;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_rpt_attrition(jsonb)', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_rpt_attrition(jsonb)', 'execute')
     or has_function_privilege('anon', 'wfo.fn_rpt_attrition_core(bigint,text,uuid,jsonb)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_rpt_attrition_core(bigint,text,uuid,jsonb)', 'execute') then
    raise exception 'RPT_ATTRITION_POSTCHECK: the functions do not have the intended ACL. Rolling back.';
  end if;
  if (select count(*) from pg_proc where oid in ('wfo.fn_rpt_attrition(jsonb)'::regprocedure, 'wfo.fn_rpt_attrition_core(bigint,text,uuid,jsonb)'::regprocedure) and prosecdef and provolatile = 's') <> 2 then
    raise exception 'RPT_ATTRITION_POSTCHECK: a function is not security definer and stable. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112287000', 'wfo_rpt_attrition');
commit;
