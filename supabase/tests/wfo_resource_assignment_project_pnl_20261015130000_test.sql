-- Behaviour suite for 20261014130000 (resource assignment allocation cap, project P&L view).
-- ⚠️ NEVER EXECUTED. Written against the migration source, syntax-checked only (pglast). NOT run against live.
-- WHERE TO RUN: a restored copy of live, AFTER this migration has been applied. Rolls everything back at the end.

begin;

create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;

do $$
declare v_org bigint := 3; v_emp uuid; v_proj1 uuid; v_proj2 uuid;
begin
  select employee_id into v_emp from wfo.wfo_employee where organization_id = v_org limit 1;
  select id into v_proj1 from mfin.project where organization_id = v_org limit 1;
  select id into v_proj2 from mfin.project where organization_id = v_org and id <> v_proj1 limit 1;
  perform pg_temp.chk('0.1 fixtures resolved (an employee and two distinct projects in org 3)', v_emp is not null and v_proj1 is not null and v_proj2 is not null);

  insert into wfo.wfo_employee_project (organization_id, employee_id, project_id, allocation_percent, start_date, is_billable, status)
  values (v_org, v_emp, v_proj1, 70, current_date, true, 'active');
  perform pg_temp.chk('D-01 a first 70% assignment is accepted', true);

  begin
    insert into wfo.wfo_employee_project (organization_id, employee_id, project_id, allocation_percent, start_date, is_billable, status)
    values (v_org, v_emp, v_proj2, 40, current_date, true, 'active');
    perform pg_temp.chk('D-02 a second, overlapping 40% assignment (70+40=110) is rejected without an override', false, 'insert succeeded; it should not have');
  exception when check_violation then
    perform pg_temp.chk('D-02 a second, overlapping 40% assignment (70+40=110) is rejected without an override', true);
  end;

  insert into wfo.wfo_employee_project (organization_id, employee_id, project_id, allocation_percent, start_date, is_billable, status, allocation_override)
  values (v_org, v_emp, v_proj2, 40, current_date, true, 'active', true);
  perform pg_temp.chk('D-03 the same overlapping 40% assignment is accepted WITH allocation_override = true', true);

  -- ════════════════════════════════════════════════════════════════════════
  -- PART E: the P&L view exists and is queryable (REHEARSAL: exact net_amount values depend on live postings;
  -- this only proves the view resolves and groups without error, not a specific total).
  -- ════════════════════════════════════════════════════════════════════════
  perform pg_temp.chk('E-01 mfin.v_project_pnl is queryable for a real project',
    (select count(*) >= 0 from mfin.v_project_pnl where project_id = v_proj1) is true);
end $$;

select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
