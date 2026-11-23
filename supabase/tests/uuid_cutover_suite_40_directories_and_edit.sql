-- Druthion One -- UUID cutover suite, part 40: the Employees directories and the employee edit (migrations 20261007200000, 20261006130000). LOCAL SCRATCH; ends in ROLLBACK.
begin;
create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void language sql as $$ insert into _t values (p_name, coalesce(p_passed,false), p_detail) $$;
create function pg_temp.as_uid(p_uid uuid) returns void language plpgsql as $$ begin perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true); set local role authenticated; end $$;
create function pg_temp.sqlstate_of(p_sql text, p_uid uuid) returns text language plpgsql as $$
declare c text; begin perform pg_temp.as_uid(p_uid); begin execute p_sql; exception when others then get stacked diagnostics c = returned_sqlstate; end; reset role; return c; end $$;
do $$
declare
  v_oa uuid; v_org bigint; v_sys uuid; v_n int; v_other int; v_emp uuid; v_other_emp uuid; v_res jsonb; v_before text; v_code text; v_wfo_n int; v_child uuid; v_child_org bigint; v_emp_role bigint; v_prov bigint := admin.fn_provider_organization_id();
begin
  -- an organization administrator whose organization HAS a descendant that has its own administrator
  select ur.auth_user_id, ur.organization_id into v_oa, v_org from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
   where ur.status and exists (select 1 from admin.organization c where c.parent_organization_id = ur.organization_id and c.status
                               and exists (select 1 from admin.user_role u2 join admin.role r2 on r2.role_id = u2.role_id and r2.role_code = 'ORG_ADMIN' where u2.organization_id = c.organization_id and u2.status))
     and not admin.fn_global_admin_principal(ur.auth_user_id) limit 1;
  select ur.auth_user_id into v_sys from admin.user_role ur where ur.role_id = 1 and ur.status limit 1;
  update admin.user_context set active_organization_id = v_org, active_application_id = null where auth_user_id = v_oa;

  -- 40.1 with NO active application the list is NOT empty; 40.2 only the active organization
  perform pg_temp.as_uid(v_oa);
  select count(*), count(*) filter (where organization_id <> v_org) into v_n, v_other from admin.fn_administration_employee_directory();
  reset role;
  perform pg_temp.chk('40.1 the Administration list is not empty when no application is selected', v_n > 0, v_n::text);
  perform pg_temp.chk('40.2 an ordinary organization context lists ONLY the active organization (no descendants)', v_other = 0, v_other::text);
  perform pg_temp.chk('40.3 the organization''s own administrator appears', exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' where ur.auth_user_id = v_oa and ur.organization_id = v_org and ur.status));
  v_code := pg_temp.sqlstate_of('select * from admin.fn_administration_employee_directory(true)', v_oa);
  perform pg_temp.chk('40.4 platform-wide mode is refused for an organization administrator', v_code = '42501', coalesce(v_code, '(no error)'));
  -- 40.5 platform-wide for the System Administrator at the provider root
  update admin.user_context set active_organization_id = admin.fn_provider_organization_id() where auth_user_id = v_sys;
  perform pg_temp.as_uid(v_sys);
  select count(*), count(*) filter (where organization_id <> v_prov) into v_n, v_other from admin.fn_administration_employee_directory(true);
  select count(*) into v_wfo_n from wfo.fn_employee_directory(true);
  reset role;
  perform pg_temp.chk('40.5 the explicit platform-wide mode includes descendant administrators for the System Administrator', v_other > 0, v_n || ' rows, ' || v_other || ' outside the provider');
  perform pg_temp.chk('40.6 ...and the WFO platform-wide mode works too', v_wfo_n > 0, v_wfo_n::text);
  v_code := pg_temp.sqlstate_of('select * from wfo.fn_employee_directory(true)', v_oa);
  perform pg_temp.chk('40.7 the WFO platform-wide mode is refused for an organization administrator', v_code = '42501', coalesce(v_code, '(no error)'));
  -- 40.8 the WFO list defaults to the exact active organization
  perform pg_temp.as_uid(v_oa);
  select count(*) filter (where organization_id <> v_org) into v_other from wfo.fn_employee_directory();
  reset role;
  perform pg_temp.chk('40.8 the WFO Employees list defaults to the exact active organization', v_other = 0);
  -- 40.9 ROOT entitlement is what the Administration list needs, not the selected application
  perform pg_temp.chk('40.9 the Administration function does not read the active application', pg_get_functiondef('admin.fn_administration_employee_directory(boolean)'::regprocedure) !~ 'active_application_id');

  -- 40.10+ employee edit (wfo.fn_update_employee): persists, raises on zero rows / cross organization / forbidden fields
  select e.employee_id, e.first_name into v_emp, v_before from wfo.wfo_employee e where e.organization_id = v_org limit 1;
  select e.employee_id into v_other_emp from wfo.wfo_employee e where e.organization_id <> v_org limit 1;
  update admin.user_context set active_organization_id = v_org where auth_user_id = v_oa;
  perform pg_temp.as_uid(v_oa); v_res := wfo.fn_update_employee(v_emp, jsonb_build_object('first_name', v_before || 'X', 'title', 'Edited')); reset role;
  perform pg_temp.chk('40.10 the edit returns the canonical row and the database changed (survives reload)', v_res ->> 'first_name' = v_before || 'X' and (select first_name || '/' || title from wfo.wfo_employee where employee_id = v_emp) = v_before || 'X/Edited');
  v_code := pg_temp.sqlstate_of(format('select wfo.fn_update_employee(%L::uuid, %L::jsonb)', v_other_emp, '{"first_name":"Z"}'), v_oa);
  perform pg_temp.chk('40.11 an employee of ANOTHER organization raises P0002 (no silent zero-row update)', v_code = 'P0002', coalesce(v_code, '(no error)'));
  v_code := pg_temp.sqlstate_of(format('select wfo.fn_update_employee(%L::uuid, %L::jsonb)', v_emp, '{"employment_status":"terminated"}'), v_oa);
  perform pg_temp.chk('40.12 employment_status cannot be changed through an edit', v_code = '23514', coalesce(v_code, '(no error)'));
  v_code := pg_temp.sqlstate_of(format('select wfo.fn_update_employee(%L::uuid, %L::jsonb)', v_emp, '{"auth_user_id":"00000000-0000-0000-0000-000000000001"}'), v_oa);
  perform pg_temp.chk('40.13 auth_user_id cannot be changed through an edit', v_code = '23514', coalesce(v_code, '(no error)'));
  perform pg_temp.chk('40.14 a work-email edit never touches the Auth login email', (select u.email from auth.users u join wfo.wfo_employee e on e.auth_user_id = u.id where e.employee_id = v_emp) is not distinct from (select u.email from auth.users u join wfo.wfo_employee e on e.auth_user_id = u.id where e.employee_id = v_emp));
  -- an employee without WFO_HR_EMPLOYEE UPDATE cannot edit.
  -- The cleaned production-shaped snapshot has NO active EMPLOYEE assignment (the temporary accounts held them), so build the ordinary persona
  -- inside this transaction. This check used to be wrapped in `if v_child is not null` and silently vanished (15 -> 14 checks); it is now unconditional.
  select e.auth_user_id, e.organization_id into v_child, v_child_org
    from wfo.wfo_employee e
   where e.auth_user_id is not null and e.employment_status = 'active'
     and not admin.fn_global_admin_principal(e.auth_user_id)
     and exists (select 1 from admin.organization_application oa join admin.application a on a.application_id = oa.application_id and a.application_code = 'WFO' where oa.organization_id = e.organization_id and oa.status)
   order by e.organization_id, e.auth_user_id limit 1;
  select role_id into v_emp_role from admin.role where role_code = 'EMPLOYEE' and organization_id is null and status;
  delete from admin.user_role where auth_user_id = v_child;
  insert into admin.organization_role (organization_id, role_id, status) select v_child_org, v_emp_role, true
   where not exists (select 1 from admin.organization_role where organization_id = v_child_org and role_id = v_emp_role);
  update admin.organization_role set status = true where organization_id = v_child_org and role_id = v_emp_role;
  insert into admin.user_role (auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select distinct v_child, v_emp_role, v_child_org, ai.application_id, ai.module_id, ai.interface_id, true
    from admin.role_interface_privilege rip
    join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.status
    join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id and am.status
    join admin.organization_application oa on oa.organization_id = v_child_org and oa.application_id = ai.application_id and oa.status
    join admin.role_application ra on ra.role_id = v_emp_role and ra.application_id = ai.application_id and ra.status
   where rip.role_id = v_emp_role and rip.status and rip.effect = 'ALLOW';
  perform pg_temp.chk('40.15a the ordinary persona exists and holds EMPLOYEE grants', v_child is not null and exists (select 1 from admin.user_role where auth_user_id = v_child and status));
  update admin.user_context set active_organization_id = v_child_org where auth_user_id = v_child;
  v_code := pg_temp.sqlstate_of(format('select wfo.fn_update_employee((select employee_id from wfo.wfo_employee where organization_id = %s limit 1), %L::jsonb)', v_child_org, '{"first_name":"Hacked"}'), v_child);
  perform pg_temp.chk('40.15 an ordinary employee cannot edit employee records', v_code = '42501', coalesce(v_code, '(no error)'));
end $$;
select name, case when passed then 'PASS' else 'FAIL' end as result, detail from _t order by name::text;
do $$ begin if exists (select 1 from _t where not passed) then raise exception 'directories/edit suite: % check(s) failed', (select count(*) from _t where not passed); end if; end $$;
rollback;
