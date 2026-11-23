-- PROPOSED -- NOT APPLIED. Reports round (file 77): the Compensation and benefits report, wfo.fn_rpt_compensation and its core.
-- Records itself in supabase_migrations.schema_migrations as 20261112289000 (name wfo_rpt_compensation). Needs file 73 (ledger 20261112285000, the report foundation) applied first.
-- Contract: src/features/wfo/contracts/reports.contracts.ts (Report). Spec: docs/WFO-REPORTS.md sections 2 to 4.
--
-- WHAT IT ADDS (five functions, no table, no data change)
--   wfo.fn_rpt_compensation(p_filters jsonb default '{}')   PUBLIC. Calls wfo.fn_rpt_begin('COMPENSATION') (28000 without a session, 42501 on must-change-password or without READ on WFO_RPT_COMPENSATION),
--                                                           then the core. Granted to authenticated and service_role, not anon.
--   wfo.fn_rpt_compensation_core(p_org, p_scope, p_caller, p_filters)   INTERNAL. Builds the Report JSON and checks no privilege (the dashboard, file 81, calls it after its own check). Revoked from users.
--   wfo.fn_rpt_comp_salary_rows / fn_rpt_comp_payslip_rows / fn_rpt_comp_group   INTERNAL helpers (revoked from users), so that the KPI, the charts and the table all read the same rows.
--
-- LIVE FACTS THE DESIGN HAD TO ADAPT TO (checked read-only on 12 Nov 2026; the repo SQL is not authoritative)
--   * There is no "salary" column. Pay is held as dated COMPONENT rows in wfo.wfo_employee_compensation (basic, hra, allowances, bonus ...; amount, currency_code, effective_from/to, status). The payroll
--     generator and fn_payroll_save_employee_compensation (file 20261102100000) both define an employee's "gross monthly" as the SUM of the rows in force on a date. This report uses exactly that definition for
--     "salary" and says so on the charts: average MONTHLY GROSS PAY (all pay components in force at the period end, or today if earlier). `frequency` is null on every live row, so it is not used.
--   * Pay bands (wfo.wfo_job_pay_band: min_amount, max_amount, currency_code, band_code) have no period field and no screen yet and hold no rows. They are compared with MONTHLY gross pay, same currency only; a job with
--     several bands is compared with the lowest minimum and the highest maximum of its bands in that currency. People whose job has no band in their currency are counted in `missing`, never guessed.
--   * wfo_benefit_enrollment (file 54d) is insert-only and versioned: an edit is a NEW row naming the row it replaces. "Current" therefore means NOT replaced by any other row AND in force on the reference date
--     (effective_from <= date and effective_to null or >= date). The spec said "effective_to null", which would also count the superseded versions; this file does not.
--     The table has no frequency column, so employer amounts are shown "as entered" (summed per currency), never annualised.
--   * Total labor cost = gross_pay of payslips of payroll runs with status processed or paid whose month (payroll_month, else period_start) falls in the filter period; draft, processing and cancelled runs are not
--     cost yet. Payslips of leavers inside the period still count (the people join is on scope and filters only, not on current status).
--   * FTE and productivity: there is no FTE or standard-hours data, so they are listed in `unavailable` and the tile `fte_cost` carries the reason.
--
-- PRIVACY (never expose an individual's pay)
--   * No employee-level row exists anywhere in the output. Every grouping (department, benefit type) goes through wfo.fn_rpt_comp_group: groups under 5 people are merged into one "Other"; "Other" is hidden if it is
--     still under 5; `suppressed` says how many people were merged or hidden. Money KPIs (labor cost, cost per employee, average salary, benefit cost) are null with a hint when fewer than 5 people stand behind them.
--   * Money is per currency everywhere: one KPI per currency (key suffixed ':<CUR>'), one chart per currency (id suffixed ':<CUR>'), never a sum across currencies.
--   * Organization comes from the caller (fn_rpt_begin / admin.fn_caller_organization_id), never from a parameter; every query is filtered by organization_id and joined to wfo.fn_rpt_people (scope + filters).
-- ACL: public function authenticated yes, anon no; core and helpers authenticated no, anon no (service_role keeps execute). SECURITY DEFINER, pinned search_path.
-- Rollback: rollbacks/77_wfo_rpt_compensation_PROPOSED_rollback.sql. Verify: 77_wfo_rpt_compensation_VERIFY.sql. Snapshot (before): 77_wfo_rpt_compensation_SNAPSHOT.sql.
begin;

do $preflight$
declare v_t text; v_c text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112289000') then raise exception 'RPT_COMP_DRIFT: ledger row 20261112289000 already exists; this file is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') then raise exception 'RPT_COMP_DRIFT: file 73 (ledger 20261112285000) is not applied; apply it first. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_begin(text)') is null or to_regprocedure('wfo.fn_rpt_people(bigint,text,uuid,jsonb)') is null or to_regprocedure('wfo.fn_rpt_period(jsonb)') is null
     or to_regprocedure('wfo.fn_rpt_group(jsonb,integer)') is null or to_regprocedure('wfo.fn_rpt_current_statuses()') is null then
    raise exception 'RPT_COMP_DRIFT: a foundation helper from file 73 is missing (fn_rpt_begin, fn_rpt_people, fn_rpt_period, fn_rpt_group, fn_rpt_current_statuses). Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_compensation(jsonb)') is not null or to_regprocedure('wfo.fn_rpt_compensation_core(bigint,text,uuid,jsonb)') is not null
     or to_regprocedure('wfo.fn_rpt_comp_salary_rows(bigint,text,uuid,jsonb,date)') is not null or to_regprocedure('wfo.fn_rpt_comp_payslip_rows(bigint,text,uuid,jsonb,date,date)') is not null
     or to_regprocedure('wfo.fn_rpt_comp_group(jsonb,text,integer)') is not null then
    raise exception 'RPT_COMP_DRIFT: one of the functions already exists. Nothing was changed.'; end if;
  foreach v_t in array array['wfo.wfo_employee', 'wfo.wfo_employee_compensation', 'wfo.wfo_payslip', 'wfo.wfo_payroll_run', 'wfo.wfo_job_pay_band', 'wfo.wfo_benefit_enrollment', 'wfo.wfo_department'] loop
    if to_regclass(v_t) is null then raise exception 'RPT_COMP_DRIFT: table % is missing. Nothing was changed.', v_t; end if;
  end loop;
  foreach v_c in array array['wfo_employee.department_id', 'wfo_employee.job_id', 'wfo_employee.employment_status', 'wfo_employee_compensation.amount', 'wfo_employee_compensation.currency_code', 'wfo_employee_compensation.effective_from',
                             'wfo_employee_compensation.effective_to', 'wfo_employee_compensation.status', 'wfo_payslip.gross_pay', 'wfo_payslip.currency_code', 'wfo_payslip.run_id', 'wfo_payroll_run.payroll_month',
                             'wfo_payroll_run.period_start', 'wfo_payroll_run.status', 'wfo_job_pay_band.min_amount', 'wfo_job_pay_band.max_amount', 'wfo_job_pay_band.currency_code', 'wfo_job_pay_band.status',
                             'wfo_benefit_enrollment.benefit_type', 'wfo_benefit_enrollment.employer_amount', 'wfo_benefit_enrollment.currency_code', 'wfo_benefit_enrollment.replaces_enrollment_id',
                             'wfo_benefit_enrollment.effective_from', 'wfo_benefit_enrollment.effective_to', 'wfo_department.department_name'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = split_part(v_c, '.', 1) and column_name = split_part(v_c, '.', 2)) then
      raise exception 'RPT_COMP_DRIFT: column % is missing. Nothing was changed.', v_c; end if;
  end loop;
end $preflight$;

-- Helper 1: each in-scope WORKING employee's monthly gross pay per currency on p_ref (sum of the component rows in force). One row per employee and currency.
create function wfo.fn_rpt_comp_salary_rows(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb, p_ref date)
returns table (employee_id uuid, department_id uuid, job_id uuid, currency_code text, monthly numeric)
language sql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  select e.employee_id, e.department_id, e.job_id, c.currency_code::text, sum(c.amount)
    from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p
    join wfo.wfo_employee e on e.employee_id = p.employee_id and e.organization_id = p_org
    join wfo.wfo_employee_compensation c on c.employee_id = e.employee_id and c.organization_id = p_org and c.status
         and c.effective_from <= p_ref and (c.effective_to is null or c.effective_to >= p_ref)
   where e.employment_status = any (wfo.fn_rpt_current_statuses())
   group by e.employee_id, e.department_id, e.job_id, c.currency_code
$f$;

-- Helper 2: payslip gross per employee, currency and month for processed/paid runs whose month falls in [p_from, p_to].
create function wfo.fn_rpt_comp_payslip_rows(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb, p_from date, p_to date)
returns table (employee_id uuid, department_id uuid, currency_code text, pay_month date, gross numeric)
language sql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  select e.employee_id, e.department_id, s.currency_code::text, date_trunc('month', coalesce(r.payroll_month, r.period_start))::date, s.gross_pay
    from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p
    join wfo.wfo_employee e on e.employee_id = p.employee_id and e.organization_id = p_org
    join wfo.wfo_payslip s on s.employee_id = e.employee_id and s.organization_id = p_org
    join wfo.wfo_payroll_run r on r.run_id = s.run_id and r.organization_id = p_org
   where r.status in ('processed', 'paid')
     and coalesce(r.payroll_month, r.period_start) >= date_trunc('month', p_from)::date and coalesce(r.payroll_month, r.period_start) <= p_to
$f$;

-- Helper 3: grouping with the under-5 rule for MONEY charts (fn_rpt_group only handles head counts).
-- p_rows = [{label, key, n (people), total (money)}]. p_mode 'avg' -> value = total / n, 'sum' -> value = total. Groups with n < p_min are merged into one "Other"
-- (key null); "Other" is hidden if its own n is still < p_min. Returns {points:[{label,key,value,extra=n}], suppressed = people in merged or hidden groups}.
create function wfo.fn_rpt_comp_group(p_rows jsonb, p_mode text, p_min integer default 5)
returns jsonb
language sql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  with r as (select x.label, x.key, x.n, x.total from jsonb_to_recordset(coalesce(p_rows, '[]'::jsonb)) as x(label text, key text, n integer, total numeric)),
       big as (select * from r where n >= p_min),
       small as (select coalesce(sum(n), 0)::integer as n, coalesce(sum(total), 0) as total, count(*) as groups from r where n < p_min),
       pts as (
         select label, key, case when p_mode = 'avg' then round(total / nullif(n, 0), 2) else total end as value, n as extra, 0 as ord from big
         union all
         select 'Other', null, case when p_mode = 'avg' then round(total / nullif(n, 0), 2) else total end, n, 1 from small where n >= p_min)
  select jsonb_build_object(
           'points', coalesce((select jsonb_agg(jsonb_build_object('label', label, 'key', key, 'value', value, 'extra', extra) order by ord, value desc nulls last, label) from pts), '[]'::jsonb),
           'suppressed', (select n from small))
$f$;

create function wfo.fn_rpt_compensation_core(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare
  v_from date; v_to date; v_pfrom date; v_pto date; v_ref date;
  v_kpis jsonb := '[]'::jsonb; v_charts jsonb := '[]'::jsonb; v_rows jsonb := '[]'::jsonb;
  v_cur text; v_g jsonb; v_pts jsonb; v_cost numeric; v_pcost numeric; v_n integer; v_pn integer; v_avg numeric; v_has_pay boolean := false;
  v_of integer; v_miss integer; v_below integer; v_within integer; v_above integer; v_min constant integer := 5;
  v_hint text := 'Fewer than 5 people: hidden so no individual''s pay can be read.';
begin
  select d.d_from, d.d_to, d.p_from, d.p_to into v_from, v_to, v_pfrom, v_pto from wfo.fn_rpt_period(p_filters) d;
  v_ref := least(v_to, current_date);

  -- Currencies present in the three money sources (current pay, payslips in the period, current benefits), so a currency with only one of them still gets its tiles.
  for v_cur in
    select c from (
      select s.currency_code as c from wfo.fn_rpt_comp_salary_rows(p_org, p_scope, p_caller, p_filters, v_ref) s
      union select s.currency_code from wfo.fn_rpt_comp_payslip_rows(p_org, p_scope, p_caller, p_filters, v_from, v_to) s
      union select b.currency_code::text from wfo.wfo_benefit_enrollment b join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p on p.employee_id = b.employee_id
             where b.organization_id = p_org and b.effective_from <= v_ref and (b.effective_to is null or b.effective_to >= v_ref)
               and not exists (select 1 from wfo.wfo_benefit_enrollment x where x.replaces_enrollment_id = b.enrollment_id)) u
    where c is not null order by c
  loop
    v_has_pay := true;

    -- KPI: total labor cost, with the previous period of equal length.
    select coalesce(sum(r.gross), 0), count(distinct r.employee_id) into v_cost, v_n from wfo.fn_rpt_comp_payslip_rows(p_org, p_scope, p_caller, p_filters, v_from, v_to) r where r.currency_code = v_cur;
    select coalesce(sum(r.gross), 0), count(distinct r.employee_id) into v_pcost, v_pn from wfo.fn_rpt_comp_payslip_rows(p_org, p_scope, p_caller, p_filters, v_pfrom, v_pto) r where r.currency_code = v_cur;
    v_kpis := v_kpis || jsonb_build_array(
      jsonb_build_object('key', 'labor_cost:' || v_cur, 'label', 'Total labor cost (' || v_cur || ')', 'value', case when v_n >= v_min then v_cost end, 'unit', 'money', 'currency', v_cur,
        'previous', case when v_pn >= v_min then v_pcost end, 'hint', case when v_n < v_min then v_hint else 'Gross pay of payslips in processed or paid runs in the period.' end, 'drill', 'COMPENSATION'),
      jsonb_build_object('key', 'cost_per_employee:' || v_cur, 'label', 'Cost per employee (' || v_cur || ')', 'value', case when v_n >= v_min then round(v_cost / v_n, 2) end, 'unit', 'money', 'currency', v_cur,
        'previous', case when v_pn >= v_min then round(v_pcost / v_pn, 2) end, 'hint', case when v_n < v_min then v_hint else 'Labor cost per paid employee; there is no FTE definition yet.' end, 'drill', 'COMPENSATION'));

    -- KPI: average salary (monthly gross, current pay of working employees).
    select count(*), avg(s.monthly) into v_n, v_avg from wfo.fn_rpt_comp_salary_rows(p_org, p_scope, p_caller, p_filters, v_ref) s where s.currency_code = v_cur;
    v_kpis := v_kpis || jsonb_build_array(
      jsonb_build_object('key', 'avg_salary:' || v_cur, 'label', 'Average monthly gross pay (' || v_cur || ')', 'value', case when v_n >= v_min then round(v_avg, 2) end, 'unit', 'money', 'currency', v_cur,
        'hint', case when v_n < v_min then v_hint else 'Sum of the pay components in force, averaged over working employees paid in this currency.' end, 'drill', 'COMPENSATION'));

    -- KPIs: benefits enrolled (people with a current enrollment) and the employer cost as entered.
    select count(distinct b.employee_id), coalesce(sum(b.employer_amount), 0) into v_n, v_cost
      from wfo.wfo_benefit_enrollment b join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p on p.employee_id = b.employee_id
     where b.organization_id = p_org and b.currency_code = v_cur and b.effective_from <= v_ref and (b.effective_to is null or b.effective_to >= v_ref)
       and not exists (select 1 from wfo.wfo_benefit_enrollment x where x.replaces_enrollment_id = b.enrollment_id);
    v_kpis := v_kpis || jsonb_build_array(
      jsonb_build_object('key', 'benefits_enrolled:' || v_cur, 'label', 'People with a benefit (' || v_cur || ')', 'value', v_n, 'unit', 'count', 'currency', v_cur, 'drill', 'COMPENSATION'),
      jsonb_build_object('key', 'benefits_employer_cost:' || v_cur, 'label', 'Employer benefit cost (' || v_cur || ')', 'value', case when v_n >= v_min then v_cost end, 'unit', 'money', 'currency', v_cur,
        'hint', case when v_n < v_min then v_hint else 'Employer amounts of current enrollments, as entered (the table has no frequency).' end, 'drill', 'COMPENSATION'));

    -- Chart: average monthly gross pay by department (people with no department are counted in `missing`).
    select count(*) into v_of from wfo.fn_rpt_comp_salary_rows(p_org, p_scope, p_caller, p_filters, v_ref) s where s.currency_code = v_cur;
    select count(*) into v_miss from wfo.fn_rpt_comp_salary_rows(p_org, p_scope, p_caller, p_filters, v_ref) s where s.currency_code = v_cur and s.department_id is null;
    select wfo.fn_rpt_comp_group(coalesce(jsonb_agg(jsonb_build_object('label', d.department_name, 'key', d.department_id, 'n', t.n, 'total', t.total)), '[]'::jsonb), 'avg', v_min) into v_g
      from (select s.department_id, count(*) as n, sum(s.monthly) as total from wfo.fn_rpt_comp_salary_rows(p_org, p_scope, p_caller, p_filters, v_ref) s
             where s.currency_code = v_cur and s.department_id is not null group by s.department_id) t
      join wfo.wfo_department d on d.department_id = t.department_id and d.organization_id = p_org;
    v_charts := v_charts || jsonb_build_array(jsonb_build_object('id', 'avg_salary_by_department:' || v_cur, 'title', 'Average monthly gross pay by department (' || v_cur || ')', 'kind', 'bars', 'unit', 'money', 'currency', v_cur,
      'series', jsonb_build_array(jsonb_build_object('name', 'Average monthly gross pay', 'points', v_g -> 'points')),
      'missing', jsonb_build_object('count', v_miss, 'of', v_of, 'field', 'department'), 'suppressed', (v_g ->> 'suppressed')::integer,
      'note', 'Departments under 5 people are merged into Other, or hidden.', 'dimension', 'department_id'));
    -- Table rollup (department x currency): headcount, average, min, max; same suppression; never an employee row.
    v_rows := v_rows || coalesce((
      select jsonb_agg(jsonb_build_object('department', t.label, 'currency', v_cur, 'headcount', t.n, 'average', t.avg, 'min', t.mn, 'max', t.mx) order by t.ord, t.label)
        from (select d.department_name as label, count(*)::integer as n, round(avg(s.monthly), 2) as avg, min(s.monthly) as mn, max(s.monthly) as mx, 0 as ord
                from wfo.fn_rpt_comp_salary_rows(p_org, p_scope, p_caller, p_filters, v_ref) s join wfo.wfo_department d on d.department_id = s.department_id and d.organization_id = p_org
               where s.currency_code = v_cur group by d.department_id, d.department_name having count(*) >= v_min
              union all
              select 'Other', sum(g.n)::integer, round(sum(g.total) / sum(g.n), 2), min(g.mn), max(g.mx), 1
                from (select count(*) as n, sum(s.monthly) as total, min(s.monthly) as mn, max(s.monthly) as mx
                        from wfo.fn_rpt_comp_salary_rows(p_org, p_scope, p_caller, p_filters, v_ref) s join wfo.wfo_department d on d.department_id = s.department_id and d.organization_id = p_org
                       where s.currency_code = v_cur group by d.department_id having count(*) < v_min) g
               having coalesce(sum(g.n), 0) >= v_min) t), '[]'::jsonb);

    -- Chart: labor cost (payslip gross) by department.
    select wfo.fn_rpt_comp_group(coalesce(jsonb_agg(jsonb_build_object('label', d.department_name, 'key', d.department_id, 'n', t.n, 'total', t.total)), '[]'::jsonb), 'sum', v_min) into v_g
      from (select r.department_id, count(distinct r.employee_id) as n, sum(r.gross) as total from wfo.fn_rpt_comp_payslip_rows(p_org, p_scope, p_caller, p_filters, v_from, v_to) r
             where r.currency_code = v_cur and r.department_id is not null group by r.department_id) t
      join wfo.wfo_department d on d.department_id = t.department_id and d.organization_id = p_org;
    select count(distinct r.employee_id), count(distinct r.employee_id) filter (where r.department_id is null) into v_of, v_miss from wfo.fn_rpt_comp_payslip_rows(p_org, p_scope, p_caller, p_filters, v_from, v_to) r where r.currency_code = v_cur;
    v_charts := v_charts || jsonb_build_array(jsonb_build_object('id', 'labor_cost_by_department:' || v_cur, 'title', 'Labor cost by department (' || v_cur || ')', 'kind', 'bars', 'unit', 'money', 'currency', v_cur,
      'series', jsonb_build_array(jsonb_build_object('name', 'Gross pay in the period', 'points', v_g -> 'points')),
      'missing', jsonb_build_object('count', v_miss, 'of', v_of, 'field', 'department'), 'suppressed', (v_g ->> 'suppressed')::integer,
      'note', 'Departments under 5 paid people are merged into Other, or hidden.', 'dimension', 'department_id'));

    -- Chart: labor cost by month (a month with fewer than 5 paid people is left out).
    select coalesce(jsonb_agg(jsonb_build_object('label', to_char(m.pay_month, 'YYYY-MM'), 'value', m.total, 'key', m.pay_month::text, 'extra', m.n) order by m.pay_month), '[]'::jsonb) into v_pts
      from (select r.pay_month, sum(r.gross) as total, count(distinct r.employee_id)::integer as n from wfo.fn_rpt_comp_payslip_rows(p_org, p_scope, p_caller, p_filters, v_from, v_to) r
             where r.currency_code = v_cur group by r.pay_month having count(distinct r.employee_id) >= v_min) m;
    v_charts := v_charts || jsonb_build_array(jsonb_build_object('id', 'labor_cost_trend:' || v_cur, 'title', 'Labor cost by month (' || v_cur || ')', 'kind', 'line', 'unit', 'money', 'currency', v_cur,
      'series', jsonb_build_array(jsonb_build_object('name', 'Gross pay', 'points', v_pts)), 'note', 'Months with fewer than 5 paid people are left out.'));

    -- Chart: salary against pay band (same-currency bands only). Counts go through fn_rpt_group (min 5).
    select count(*) filter (where b.mn is not null), count(*) filter (where b.mn is null),
           count(*) filter (where b.mn is not null and s.monthly < b.mn), count(*) filter (where b.mn is not null and s.monthly >= b.mn and s.monthly <= b.mx), count(*) filter (where b.mn is not null and s.monthly > b.mx)
      into v_of, v_miss, v_below, v_within, v_above
      from wfo.fn_rpt_comp_salary_rows(p_org, p_scope, p_caller, p_filters, v_ref) s
      left join (select pb.job_id, min(pb.min_amount) as mn, max(pb.max_amount) as mx from wfo.wfo_job_pay_band pb where pb.organization_id = p_org and pb.status and pb.currency_code = v_cur group by pb.job_id) b on b.job_id = s.job_id
     where s.currency_code = v_cur;
    v_g := wfo.fn_rpt_group(jsonb_build_array(jsonb_build_object('label', 'Below band', 'key', 'below', 'value', v_below), jsonb_build_object('label', 'Within band', 'key', 'within', 'value', v_within),
                                              jsonb_build_object('label', 'Above band', 'key', 'above', 'value', v_above)), v_min);
    v_charts := v_charts || jsonb_build_array(jsonb_build_object('id', 'salary_vs_band:' || v_cur, 'title', 'Monthly gross pay against pay band (' || v_cur || ')', 'kind', 'columns', 'unit', 'count', 'currency', v_cur,
      'series', jsonb_build_array(jsonb_build_object('name', 'People', 'points', v_g -> 'points')),
      'missing', jsonb_build_object('count', v_miss, 'of', v_of + v_miss, 'field', 'pay band in this currency'), 'suppressed', (v_g ->> 'suppressed')::integer,
      'note', 'Bands have no period field, so they are compared with monthly gross pay.'));

    -- Chart: benefits by type (employer amount as entered; types under 5 people merged or hidden).
    select wfo.fn_rpt_comp_group(coalesce(jsonb_agg(jsonb_build_object('label', initcap(t.benefit_type), 'key', t.benefit_type, 'n', t.n, 'total', t.total)), '[]'::jsonb), 'sum', v_min) into v_g
      from (select b.benefit_type, count(distinct b.employee_id) as n, sum(b.employer_amount) as total
              from wfo.wfo_benefit_enrollment b join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p on p.employee_id = b.employee_id
             where b.organization_id = p_org and b.currency_code = v_cur and b.effective_from <= v_ref and (b.effective_to is null or b.effective_to >= v_ref)
               and not exists (select 1 from wfo.wfo_benefit_enrollment x where x.replaces_enrollment_id = b.enrollment_id) group by b.benefit_type) t;
    v_charts := v_charts || jsonb_build_array(jsonb_build_object('id', 'benefits_by_type:' || v_cur, 'title', 'Employer benefit cost by type (' || v_cur || ')', 'kind', 'bars', 'unit', 'money', 'currency', v_cur,
      'series', jsonb_build_array(jsonb_build_object('name', 'Employer amount', 'points', v_g -> 'points')), 'suppressed', (v_g ->> 'suppressed')::integer,
      'note', 'Types with fewer than 5 people are merged into Other, or hidden. Amounts as entered.'));
  end loop;

  -- No money at all: say so with an empty, honest tile instead of nothing.
  if not v_has_pay then
    v_kpis := v_kpis || jsonb_build_array(
      jsonb_build_object('key', 'labor_cost', 'label', 'Total labor cost', 'value', null, 'unit', 'money', 'hint', 'No payroll runs in this period.', 'drill', 'COMPENSATION'),
      jsonb_build_object('key', 'avg_salary', 'label', 'Average monthly gross pay', 'value', null, 'unit', 'money', 'hint', 'No pay components recorded for the people selected.', 'drill', 'COMPENSATION'));
  end if;
  v_kpis := v_kpis || jsonb_build_array(jsonb_build_object('key', 'fte_cost', 'label', 'Cost per FTE', 'value', null, 'unit', 'money', 'unavailable', 'There is no full-time-equivalent or standard-hours data yet.'));

  return jsonb_build_object('code', 'COMPENSATION', 'scope', p_scope, 'period', jsonb_build_object('from', v_from, 'to', v_to), 'kpis', v_kpis, 'charts', v_charts,
    'table', jsonb_build_object('columns', jsonb_build_array(jsonb_build_object('key', 'department', 'label', 'Department', 'type', 'text'), jsonb_build_object('key', 'currency', 'label', 'Currency', 'type', 'text'),
        jsonb_build_object('key', 'headcount', 'label', 'Headcount', 'type', 'number'), jsonb_build_object('key', 'average', 'label', 'Average monthly gross', 'type', 'money'),
        jsonb_build_object('key', 'min', 'label', 'Lowest', 'type', 'money'), jsonb_build_object('key', 'max', 'label', 'Highest', 'type', 'money')), 'rows', v_rows),
    'unavailable', jsonb_build_array(jsonb_build_object('label', 'Cost and pay per FTE', 'reason', 'There is no full-time-equivalent or standard-hours data.'),
                                     jsonb_build_object('label', 'Productivity per FTE', 'reason', 'There is no output or FTE data to measure it against.')));
end
$f$;

create function wfo.fn_rpt_compensation(p_filters jsonb default '{}'::jsonb)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_org bigint; v_scope text; v_caller uuid;
begin
  -- fn_rpt_begin raises 28000 (no session), 42501 (must change password, or no READ on WFO_RPT_COMPENSATION) and takes the organization from admin.fn_caller_organization_id().
  select b.org, b.scope, b.caller_employee_id into v_org, v_scope, v_caller from wfo.fn_rpt_begin('COMPENSATION') b;
  return wfo.fn_rpt_compensation_core(v_org, v_scope, v_caller, coalesce(p_filters, '{}'::jsonb));
end
$f$;

revoke all on function wfo.fn_rpt_compensation(jsonb), wfo.fn_rpt_compensation_core(bigint, text, uuid, jsonb), wfo.fn_rpt_comp_salary_rows(bigint, text, uuid, jsonb, date),
  wfo.fn_rpt_comp_payslip_rows(bigint, text, uuid, jsonb, date, date), wfo.fn_rpt_comp_group(jsonb, text, integer) from public, anon, authenticated;
grant execute on function wfo.fn_rpt_compensation(jsonb) to authenticated, service_role;
grant execute on function wfo.fn_rpt_compensation_core(bigint, text, uuid, jsonb), wfo.fn_rpt_comp_salary_rows(bigint, text, uuid, jsonb, date),
  wfo.fn_rpt_comp_payslip_rows(bigint, text, uuid, jsonb, date, date), wfo.fn_rpt_comp_group(jsonb, text, integer) to service_role;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_rpt_compensation(jsonb)', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_rpt_compensation(jsonb)', 'execute')
     or has_function_privilege('anon', 'wfo.fn_rpt_compensation_core(bigint,text,uuid,jsonb)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_rpt_compensation_core(bigint,text,uuid,jsonb)', 'execute')
     or has_function_privilege('authenticated', 'wfo.fn_rpt_comp_salary_rows(bigint,text,uuid,jsonb,date)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_rpt_comp_payslip_rows(bigint,text,uuid,jsonb,date,date)', 'execute')
     or has_function_privilege('authenticated', 'wfo.fn_rpt_comp_group(jsonb,text,integer)', 'execute') or has_function_privilege('anon', 'wfo.fn_rpt_comp_group(jsonb,text,integer)', 'execute') then
    raise exception 'RPT_COMP_POSTCHECK: the functions do not have the intended ACL. Rolling back.';
  end if;
  if exists (select 1 from pg_proc where oid in ('wfo.fn_rpt_compensation(jsonb)'::regprocedure, 'wfo.fn_rpt_compensation_core(bigint,text,uuid,jsonb)'::regprocedure) and not prosecdef) then
    raise exception 'RPT_COMP_POSTCHECK: a function is not SECURITY DEFINER. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112289000', 'wfo_rpt_compensation');
commit;
