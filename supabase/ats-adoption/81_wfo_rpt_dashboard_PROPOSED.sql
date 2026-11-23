-- PROPOSED -- NOT APPLIED. Reports program, file 81: the organization-admin workforce dashboard in ONE call. Needs files 73 to 80 (foundation, the seven report cores).
-- Records itself in supabase_migrations.schema_migrations as 20261112293000 (name wfo_rpt_dashboard). Creates wfo.fn_rpt_kpi_pick (internal) and wfo.fn_rpt_dashboard(jsonb). Return shape: Dashboard in src/features/wfo/contracts/reports.contracts.ts.
-- DESIGN: the dashboard does NOT recompute anything. For every report the caller may read (WFO_RPT_<code> READ) it calls that report's own core (wfo.fn_rpt_<x>_core), so a tile and its report can never disagree
--   (acceptance check 1 of the design). A report the caller may not read is simply absent from `sections` and its core is never run: pay data never reaches someone who lacks Compensation.
-- STRIP (headline numbers, in this order, each only when its source report is readable): Total employees, Active (HEADCOUNT, selected period); New hires (30 days) and Exits (30 days) (HEADCOUNT run for the last 30 days);
--   Attrition (12 months) (ATTRITION run for the last 365 days); On leave today and Attendance rate (ATTENDANCE, selected period); Open positions (RECRUITMENT). Each carries `drill` = the report to open on click.
-- EXTRAS (each gated separately): projects and bench (READ on WFO_RES_PROJECT or WFO_RES_BENCH; organization scope only), the five oldest pending leave requests (needs the Attendance report), birthdays and work anniversaries
--   in the next 14 days (birthdays also need READ on WFO_HR_EMP_PERSONAL; anniversaries need only the Headcount report), the latest payroll run and draft runs (needs the Compensation report).
-- Scope: ORG for an organization admin or anyone holding READ on WFO_HR_EMPLOYEE; otherwise TEAM (direct reports only), exactly as wfo.fn_rpt_begin decides.
-- Read-only (stable). Nothing is backed up because no existing object is changed.
begin;

do $preflight$
declare v_f text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112293000') then raise exception 'RPTDASH_DRIFT: ledger row 20261112293000 already exists; this file is already applied. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_dashboard(jsonb)') is not null or to_regprocedure('wfo.fn_rpt_kpi_pick(jsonb,text,text,text)') is not null then raise exception 'RPTDASH_DRIFT: an object this file creates already exists. Nothing was changed.'; end if;
  foreach v_f in array array['wfo.fn_rpt_begin(text)', 'wfo.fn_rpt_people(bigint,text,uuid,jsonb)', 'wfo.fn_rpt_period(jsonb)',
      'wfo.fn_rpt_headcount_core(bigint,text,uuid,jsonb)', 'wfo.fn_rpt_attrition_core(bigint,text,uuid,jsonb)', 'wfo.fn_rpt_attendance_core(bigint,text,uuid,jsonb)', 'wfo.fn_rpt_compensation_core(bigint,text,uuid,jsonb)',
      'wfo.fn_rpt_recruitment_core(bigint,text,uuid,jsonb)', 'wfo.fn_rpt_diversity_core(bigint,text,uuid,jsonb)', 'wfo.fn_rpt_compliance_core(bigint,text,uuid,jsonb)',
      'wfo.fn_caller_is_org_admin(bigint)', 'wfo.fn_current_employee_id()'] loop
    if to_regprocedure(v_f) is null then raise exception 'RPTDASH_DRIFT: % is missing (apply files 69 and 73 to 80 first). Nothing was changed.', v_f; end if;
  end loop;
  if to_regclass('mfin.project') is null or to_regclass('wfo.wfo_employee_project') is null or to_regclass('wfo.wfo_payroll_run') is null or to_regclass('wfo.wfo_leave_request') is null or to_regclass('wfo.wfo_employee_personal') is null then
    raise exception 'RPTDASH_DRIFT: a table the dashboard reads is missing. Nothing was changed.';
  end if;
end $preflight$;

-- internal: one KPI out of a KPI array, relabelled and given its drill target (null when the key is absent)
create function wfo.fn_rpt_kpi_pick(p_kpis jsonb, p_key text, p_label text, p_drill text) returns jsonb
language sql immutable set search_path to 'pg_catalog', 'pg_temp' as $f$
  select jsonb_set(jsonb_set(k.v, '{drill}', to_jsonb(p_drill)), '{label}', to_jsonb(coalesce(p_label, k.v ->> 'label')))
  from jsonb_array_elements(coalesce(p_kpis, '[]'::jsonb)) k (v) where k.v ->> 'key' = p_key limit 1
$f$;
revoke all on function wfo.fn_rpt_kpi_pick(jsonb, text, text, text) from public, anon, authenticated;

create function wfo.fn_rpt_dashboard(p_filters jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare
  v_org bigint; v_scope text; v_caller uuid; v_today date := current_date; v_first text; v_c text; r jsonb;
  v_can text[] := '{}'; v_full jsonb := '{}'::jsonb; v_sections jsonb := '{}'::jsonb; v_strip jsonb := '[]'::jsonb; v_k jsonb;
  v_f30 jsonb; v_f12 jsonb; v_hc30 jsonb; v_at12 jsonb; v_period jsonb;
  v_projects jsonb := null; v_pending jsonb := null; v_upcoming jsonb := null; v_payroll jsonb := null;
  v_without int; v_active int;
begin
  if auth.uid() is null then raise exception 'No active session.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  p_filters := coalesce(p_filters, '{}'::jsonb);
  foreach v_c in array array['HEADCOUNT', 'ATTRITION', 'ATTENDANCE', 'COMPENSATION', 'RECRUITMENT', 'DIVERSITY', 'COMPLIANCE'] loop
    if admin.fn_has_interface_privilege_in_org(v_org, array['WFO_RPT_' || v_c], 'READ') then v_can := v_can || v_c; end if;
  end loop;
  if coalesce(array_length(v_can, 1), 0) = 0 then raise exception 'Not authorized to view workforce reports.' using errcode = '42501'; end if;
  v_first := v_can[1];
  select b.scope, b.caller_employee_id into v_scope, v_caller from wfo.fn_rpt_begin(v_first) b;
  select jsonb_build_object('from', p.d_from, 'to', p.d_to) into v_period from wfo.fn_rpt_period(p_filters) p;

  -- every readable report, through its own core
  foreach v_c in array v_can loop
    execute format('select wfo.%I($1, $2, $3, $4)', 'fn_rpt_' || lower(v_c) || '_core') into r using v_org, v_scope, v_caller, p_filters;
    v_full := v_full || jsonb_build_object(v_c, r);
    v_sections := v_sections || jsonb_build_object(v_c, jsonb_build_object('kpis', coalesce(r -> 'kpis', '[]'::jsonb), 'charts', coalesce(r -> 'charts', '[]'::jsonb), 'unavailable', coalesce(r -> 'unavailable', '[]'::jsonb)));
  end loop;

  -- headline strip
  v_f30 := p_filters || jsonb_build_object('from', v_today - 30, 'to', v_today);
  v_f12 := p_filters || jsonb_build_object('from', v_today - 365, 'to', v_today);
  if 'HEADCOUNT' = any (v_can) then
    execute 'select wfo.fn_rpt_headcount_core($1, $2, $3, $4)' into v_hc30 using v_org, v_scope, v_caller, v_f30;
    foreach v_k in array array[wfo.fn_rpt_kpi_pick(v_full -> 'HEADCOUNT' -> 'kpis', 'total_employees', null, 'HEADCOUNT'), wfo.fn_rpt_kpi_pick(v_full -> 'HEADCOUNT' -> 'kpis', 'active', null, 'HEADCOUNT'),
                              wfo.fn_rpt_kpi_pick(v_hc30 -> 'kpis', 'new_hires', 'New hires (30 days)', 'HEADCOUNT'), wfo.fn_rpt_kpi_pick(v_hc30 -> 'kpis', 'exits', 'Exits (30 days)', 'ATTRITION')] loop
      if v_k is not null then v_strip := v_strip || jsonb_build_array(v_k); end if;
    end loop;
  end if;
  if 'ATTRITION' = any (v_can) then
    execute 'select wfo.fn_rpt_attrition_core($1, $2, $3, $4)' into v_at12 using v_org, v_scope, v_caller, v_f12;
    v_k := wfo.fn_rpt_kpi_pick(v_at12 -> 'kpis', 'attrition_rate', 'Attrition (12 months)', 'ATTRITION');
    if v_k is not null then v_strip := v_strip || jsonb_build_array(v_k); end if;
  end if;
  if 'ATTENDANCE' = any (v_can) then
    foreach v_k in array array[wfo.fn_rpt_kpi_pick(v_full -> 'ATTENDANCE' -> 'kpis', 'on_leave_today', null, 'ATTENDANCE'), wfo.fn_rpt_kpi_pick(v_full -> 'ATTENDANCE' -> 'kpis', 'attendance_rate', null, 'ATTENDANCE')] loop
      if v_k is not null then v_strip := v_strip || jsonb_build_array(v_k); end if;
    end loop;
  end if;
  if 'RECRUITMENT' = any (v_can) then
    v_k := wfo.fn_rpt_kpi_pick(v_full -> 'RECRUITMENT' -> 'kpis', 'open_positions', null, 'RECRUITMENT');
    if v_k is not null then v_strip := v_strip || jsonb_build_array(v_k); end if;
  end if;

  -- projects and bench (organization scope only)
  if v_scope = 'ORG' and (admin.fn_has_interface_privilege_in_org(v_org, array['WFO_RES_PROJECT'], 'READ') or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_RES_BENCH'], 'READ')) then
    select count(*) filter (where not exists (select 1 from wfo.wfo_employee_project a where a.project_id = p.id and a.status <> 'cancelled')), count(*)
      into v_without, v_active from mfin.project p where p.organization_id = v_org and p.lifecycle_status_code <> 'CANCELLED';
    v_projects := jsonb_build_object(
      'kpis', jsonb_build_array(
        jsonb_build_object('key', 'projects_without_assignees', 'label', 'Projects without assigned employees', 'value', v_without, 'unit', 'count', 'drill', null),
        jsonb_build_object('key', 'active_projects', 'label', 'Projects not cancelled', 'value', v_active, 'unit', 'count', 'drill', null)),
      'charts', jsonb_build_array(
        jsonb_build_object('id', 'resources_by_project', 'title', 'Resources per project', 'kind', 'bars', 'unit', 'count', 'missing', null, 'suppressed', 0, 'note', null, 'dimension', null,
          'series', jsonb_build_array(jsonb_build_object('name', 'People', 'points', coalesce((
            select jsonb_agg(jsonb_build_object('label', s.name, 'value', s.n, 'key', s.id) order by s.n desc, s.name)
            from (select p.id, coalesce(p.project_name, p.project_code) as name, count(distinct a.employee_id)::int as n
                  from wfo.wfo_employee_project a join mfin.project p on p.id = a.project_id and p.organization_id = v_org and p.lifecycle_status_code <> 'CANCELLED'
                  where a.organization_id = v_org and a.status <> 'cancelled' group by p.id, p.project_name, p.project_code order by n desc, 2 limit 10) s), '[]'::jsonb)))),
        jsonb_build_object('id', 'bench_status', 'title', 'Bench and availability', 'kind', 'donut', 'unit', 'count', 'missing', null, 'suppressed', 0, 'note', null, 'dimension', null,
          'series', jsonb_build_array(jsonb_build_object('name', 'People', 'points', coalesce((
            select jsonb_agg(jsonb_build_object('label', s.label, 'value', s.n, 'key', s.label) order by s.ord)
            from (select case e.bench_status when 'available' then 'On bench' when 'partially_allocated' then 'Partly allocated' else 'Fully allocated' end as label,
                         case e.bench_status when 'available' then 1 when 'partially_allocated' then 2 else 3 end as ord, count(*)::int as n
                  from wfo.wfo_employee e join wfo.fn_rpt_people(v_org, v_scope, v_caller, p_filters) pp on pp.employee_id = e.employee_id
                  where e.organization_id = v_org and e.employment_status = any (wfo.fn_rpt_current_statuses()) and e.bench_status in ('available', 'partially_allocated', 'allocated')
                  group by 1, 2) s), '[]'::jsonb))))),
      'unavailable', '[]'::jsonb);
  end if;

  -- five oldest pending leave requests
  if 'ATTENDANCE' = any (v_can) then
    select coalesce(jsonb_agg(s.x order by s.at), '[]'::jsonb) into v_pending
    from (select coalesce(lr.submitted_at, lr.created_at) as at,
                 jsonb_build_object('leave_request_id', lr.leave_request_id, 'employee_name', trim(e.first_name || ' ' || e.last_name), 'leave_type', coalesce(lt.leave_type_name, lr.leave_type),
                                    'start_date', lr.start_date, 'end_date', lr.end_date, 'days', lr.days, 'requested_at', coalesce(lr.submitted_at, lr.created_at)) as x
          from wfo.wfo_leave_request lr
          join wfo.wfo_employee e on e.employee_id = lr.employee_id and e.organization_id = v_org
          join wfo.fn_rpt_people(v_org, v_scope, v_caller, p_filters) pp on pp.employee_id = lr.employee_id
          left join wfo.wfo_leave_type lt on lt.leave_type_id = lr.leave_type_id
          where lr.organization_id = v_org and lr.status = 'pending' order by 1 limit 5) s;
  end if;

  -- birthdays (needs the personal-data privilege) and work anniversaries, next 14 days
  if 'HEADCOUNT' = any (v_can) then
    select coalesce(jsonb_agg(s.x order by s.on_date, s.nm), '[]'::jsonb) into v_upcoming
    from (
      select n.on_date, n.nm, jsonb_build_object('employee_name', n.nm, 'kind', n.kind, 'on', n.on_date, 'years', n.yrs) as x
      from (
        select b.nm, 'anniversary'::text as kind, b.next_on as on_date, (extract(year from b.next_on) - extract(year from b.d))::int as yrs
        from (select trim(e.first_name || ' ' || e.last_name) as nm, e.hire_date as d,
                     (case when (e.hire_date + make_interval(years => (extract(year from v_today) - extract(year from e.hire_date))::int))::date < v_today
                           then (e.hire_date + make_interval(years => (extract(year from v_today) - extract(year from e.hire_date))::int + 1))::date
                           else (e.hire_date + make_interval(years => (extract(year from v_today) - extract(year from e.hire_date))::int))::date end) as next_on
              from wfo.wfo_employee e join wfo.fn_rpt_people(v_org, v_scope, v_caller, p_filters) pp on pp.employee_id = e.employee_id
              where e.organization_id = v_org and e.employment_status = any (wfo.fn_rpt_current_statuses()) and e.hire_date is not null) b
        where b.next_on <= v_today + 14 and extract(year from b.next_on) - extract(year from b.d) >= 1
        union all
        select b.nm, 'birthday', b.next_on, null
        from (select trim(e.first_name || ' ' || e.last_name) as nm,
                     (case when (pe.date_of_birth + make_interval(years => (extract(year from v_today) - extract(year from pe.date_of_birth))::int))::date < v_today
                           then (pe.date_of_birth + make_interval(years => (extract(year from v_today) - extract(year from pe.date_of_birth))::int + 1))::date
                           else (pe.date_of_birth + make_interval(years => (extract(year from v_today) - extract(year from pe.date_of_birth))::int))::date end) as next_on
              from wfo.wfo_employee e join wfo.fn_rpt_people(v_org, v_scope, v_caller, p_filters) pp on pp.employee_id = e.employee_id
              join wfo.wfo_employee_personal pe on pe.employee_id = e.employee_id and pe.organization_id = v_org
              where admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_PERSONAL'], 'READ')
                and e.organization_id = v_org and e.employment_status = any (wfo.fn_rpt_current_statuses()) and pe.date_of_birth is not null) b
        where b.next_on <= v_today + 14) n
      order by n.on_date, n.nm limit 10) s;
  end if;

  -- payroll status (needs the Compensation report)
  if 'COMPENSATION' = any (v_can) then
    select jsonb_build_object(
      'latest', (select jsonb_build_object('run_id', pr.run_id, 'period_label', to_char(coalesce(pr.payroll_month, pr.period_start), 'Mon YYYY'), 'status', pr.status, 'currency_code', pr.currency_code, 'total_gross', pr.total_gross, 'employee_count', pr.employee_count)
                 from wfo.wfo_payroll_run pr where pr.organization_id = v_org and pr.status <> 'cancelled' order by coalesce(pr.payroll_month, pr.period_start) desc, pr.created_at desc limit 1),
      'draft_runs', (select count(*) from wfo.wfo_payroll_run pr where pr.organization_id = v_org and pr.status = 'draft')) into v_payroll;
  end if;

  return jsonb_build_object('scope', v_scope, 'period', v_period, 'strip', v_strip, 'sections', v_sections, 'projects', v_projects,
                            'pending_leave', v_pending, 'upcoming', v_upcoming, 'payroll', v_payroll);
end
$f$;
revoke all on function wfo.fn_rpt_dashboard(jsonb) from public, anon;
grant execute on function wfo.fn_rpt_dashboard(jsonb) to authenticated, service_role;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_rpt_dashboard(jsonb)', 'execute') then raise exception 'RPTDASH_POSTCHECK: anon can run the dashboard. Rolling back.'; end if;
  if not has_function_privilege('authenticated', 'wfo.fn_rpt_dashboard(jsonb)', 'execute') then raise exception 'RPTDASH_POSTCHECK: authenticated cannot run the dashboard. Rolling back.'; end if;
  if has_function_privilege('authenticated', 'wfo.fn_rpt_kpi_pick(jsonb,text,text,text)', 'execute') then raise exception 'RPTDASH_POSTCHECK: the internal KPI helper is callable by users. Rolling back.'; end if;
  if not (select p.prosecdef from pg_proc p where p.oid = to_regprocedure('wfo.fn_rpt_dashboard(jsonb)')) then raise exception 'RPTDASH_POSTCHECK: the dashboard is not security definer. Rolling back.'; end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112293000', 'wfo_rpt_dashboard');
commit;
