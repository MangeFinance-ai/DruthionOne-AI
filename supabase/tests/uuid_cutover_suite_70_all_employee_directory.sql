-- Druthion One -- UUID cutover suite, part 70: Administration > Employees lists EVERY employee of the authorized active organization with its login state (migration 20261007201000), exact organization
-- isolation, the permission boundary, and the database-owned APP_USERS route. LOCAL SCRATCH; ends in ROLLBACK.
begin;
create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void language sql as $$ insert into _t values (p_name, coalesce(p_passed,false), p_detail) $$;
create function pg_temp.as_uid(p_uid uuid) returns void language plpgsql as $$ begin perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true); set local role authenticated; end $$;
create function pg_temp.sqlstate_of(p_sql text, p_uid uuid) returns text language plpgsql as $$
declare c text; begin perform pg_temp.as_uid(p_uid); begin execute p_sql; exception when others then get stacked diagnostics c = returned_sqlstate; end; reset role; return c; end $$;
do $$
declare
  v_oa uuid; v_org bigint; v_plain uuid; v_nologin uuid; v_employees int; v_n int; v_other int; v_states text; v_code text; v_plain_org bigint; v_has_plain boolean; v_has_nologin boolean; v_states_ok boolean;
begin
  select ur.auth_user_id, ur.organization_id into v_oa, v_org from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
   where ur.status and not admin.fn_global_admin_principal(ur.auth_user_id)
     and (select count(*) from wfo.wfo_employee e where e.organization_id = ur.organization_id) >= 2 limit 1;
  -- a plain employee (no administrator template) and a second employee who will have NO login, both in the same organization
  select e.auth_user_id into v_plain from wfo.wfo_employee e where e.organization_id = v_org and e.auth_user_id <> v_oa and e.auth_user_id is not null
     and not exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id where ur.auth_user_id = e.auth_user_id and ur.status and r.role_code in ('ADMIN', 'ORG_ADMIN')) limit 1;
  if v_plain is null then
    -- the scratch data has no plain employee there: create one by stripping the administrator roles of another member (inside this rolled-back transaction)
    select e.auth_user_id into v_plain from wfo.wfo_employee e where e.organization_id = v_org and e.auth_user_id <> v_oa and e.auth_user_id is not null limit 1;
    delete from admin.user_role where auth_user_id = v_plain and organization_id = v_org and role_id in (select role_id from admin.role where role_code in ('ADMIN', 'ORG_ADMIN'));
  end if;
  update admin.user_context set active_organization_id = v_org, active_application_id = null where auth_user_id = v_oa;

  select count(*) into v_employees from wfo.wfo_employee where organization_id = v_org;

  -- 70.1-70.3 every employee of the active organization is listed, including a plain employee who is not an administrator
  perform pg_temp.as_uid(v_oa);
  select count(*), count(*) filter (where d.organization_id <> v_org), bool_or(d.auth_user_id = v_plain) into v_n, v_other, v_has_plain from admin.fn_administration_employee_directory() d;
  reset role;
  perform pg_temp.chk('70.1 row count equals the organization''s employee count', v_n = v_employees, v_n || ' vs ' || v_employees);
  perform pg_temp.chk('70.2 exact organization isolation: no row from any other organization', v_other = 0, v_other::text);
  perform pg_temp.chk('70.3 a plain (non-administrator) employee is listed', coalesce(v_has_plain, false));

  -- 70.4/70.5 an employee without an Auth account is listed as NO_LOGIN with a NULL auth_user_id
  select e.auth_user_id into v_nologin from wfo.wfo_employee e where e.organization_id = v_org and e.auth_user_id not in (v_oa, v_plain) limit 1;
  if v_nologin is null then v_nologin := v_plain; end if;
  update wfo.wfo_employee set auth_user_id = null where organization_id = v_org and auth_user_id = v_nologin;
  perform pg_temp.as_uid(v_oa);
  select string_agg(distinct d.account_state, ',' order by d.account_state), bool_or(d.account_state = 'NO_LOGIN' and d.auth_user_id is null),
         bool_and(d.account_state in ('NO_LOGIN', 'LOGIN_DISABLED', 'PENDING_ACTIVATION', 'PASSWORD_CHANGE_REQUIRED', 'ACTIVE'))
    into v_states, v_has_nologin, v_states_ok from admin.fn_administration_employee_directory() d;
  reset role;
  perform pg_temp.chk('70.4 an employee with no login is listed as NO_LOGIN with a NULL auth_user_id', coalesce(v_has_nologin, false), v_states);
  perform pg_temp.chk('70.5 only the five known login states appear', coalesce(v_states_ok, false), v_states);

  -- 70.6 the permission boundary is unchanged: an employee holding no APP_USERS grant is refused (42501), never given a narrower list
  select e.auth_user_id, e.organization_id into v_plain, v_plain_org from wfo.wfo_employee e where e.auth_user_id is not null
     and not exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id where ur.auth_user_id = e.auth_user_id and ur.status and r.role_code in ('ADMIN', 'ORG_ADMIN', 'PLATFORM_ADMINISTRATOR', 'DTS_CORE_ADMIN'))
     and not admin.fn_global_admin_principal(e.auth_user_id)
     and not admin.fn_has_interface_privilege_in_org_or_ancestor(e.organization_id, array['APP_USERS']::text[], 'READ') limit 1;
  if v_plain is not null then
    update admin.user_context set active_organization_id = v_plain_org where auth_user_id = v_plain;
    v_code := pg_temp.sqlstate_of('select * from admin.fn_administration_employee_directory()', v_plain);
    perform pg_temp.chk('70.6 a caller without the APP_USERS grant is refused with 42501', v_code = '42501', coalesce(v_code, '(no error)'));
  end if;

  -- 70.7 the database-owned route for APP_USERS is the Employees page
  perform pg_temp.chk('70.7 application_interface.route for APP_USERS is /admin/employees', (select route from admin.application_interface where interface_code = 'APP_USERS') = '/admin/employees');
  perform pg_temp.chk('70.8 the directory no longer carries the administrator/login governance filter', pg_get_functiondef('admin.fn_administration_employee_directory(boolean)'::regprocedure) !~ 'ORG_ADMIN');
end $$;

select name, case when passed then 'PASS' else 'FAIL' end as result, detail from _t order by name::text;
do $$ begin if exists (select 1 from _t where not passed) then raise exception 'all-employee directory suite: % check(s) failed', (select count(*) from _t where not passed); end if; end $$;
rollback;
