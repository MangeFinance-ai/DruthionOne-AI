-- Druthion One -- behaviour suite for migration 20260930303000 (wfo.fn_can_provision_employee_login: WFO-scoped login-authorization helper).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only syntax-checked (pglast). A failing check is a
--    finding to triage -- but NONE may be deleted to make a run green.
--
-- WHAT THIS PROVES:
--   (a) a WFO-only-privileged organization administrator CAN now create an employee WITH a login end to end (this exact scenario failed
--       one call deeper even after 20260930302000, on admin.fn_can_reset_user_credentials' Hub-scoped gate);
--   (b) a caller lacking WFO login-provisioning authority is still refused;
--   (c) the new helper is internal only -- no client-facing role holds direct EXECUTE;
--   (d) admin.fn_can_reset_user_credentials is completely untouched.

begin;

create temporary table _t (name text, passed boolean, detail text) on commit drop;
create temporary table _ctx (k text primary key, v text) on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;
create function pg_temp.cx(p_k text) returns text language sql as $$ select v from _ctx where k = p_k $$;
create function pg_temp.app(p_code text) returns bigint language sql as $$ select application_id from admin.application where application_code = p_code $$;

create function pg_temp.mkuser_for(p_email text, p_caller uuid) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_app_meta_data)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now(),
          jsonb_build_object('must_change_password', false, 'provisioning',
            jsonb_build_object('purpose', 'employee-login', 'caller', p_caller::text, 'request_id', 'req-' || lower(p_email), 'created_at', now())));
  return v;
end $$;

create function pg_temp.run(p_uid uuid, p_sql text, out result jsonb, out err text) language plpgsql as $$
begin
  perform set_config('request.jwt.claims', jsonb_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  execute p_sql into result;
  perform set_config('role', 'none', true);
exception when others then
  perform set_config('role', 'none', true);
  err := sqlstate || ': ' || sqlerrm;
end $$;

create function pg_temp.geo() returns table(country_id bigint, state_id bigint, city_id bigint) language sql as $$
  select s.country_id, s.state_id, c.city_id from admin.city c join admin.state s on s.state_id = c.state_id
  where c.status = true and s.status = true order by c.city_id limit 1
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES -- one organization, and a login whose role grants ONLY WFO_HR_EMPLOYEE + WFO_HR_EMP_LOGIN CREATE (no Administration Hub
-- interface at all, no `admin.fn_can_manage_user_organization`-satisfying grant anywhere)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; ob bigint; geo record; admin_u uuid; wfo_u uuid;
  v_wfo bigint := pg_temp.app('WFO'); v_role_id bigint; v_iface_emp bigint; v_iface_login bigint;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_platform is not null);
  select * into geo from pg_temp.geo();
  admin_u := pg_temp.mkuser_for('zz-loginfix-admin@guard.test', v_platform);

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_setup(%L::jsonb)',
    jsonb_build_object(
      'organization', jsonb_build_object('parent_organization_id', null, 'code', 'ZZLOGINFIX', 'name', 'Login Fix Test',
        'type', 'OPERATING_ENTITY', 'country_id', geo.country_id, 'state_id', geo.state_id, 'city_id', geo.city_id,
        'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
      'application_ids', to_jsonb(array[v_wfo]),
      'admin', jsonb_build_object('auth_user_id', admin_u, 'login_email', 'zz-loginfix-admin@guard.test', 'invitation_email', 'zz-loginfix-admin@guard.test',
        'request_id', 'req-zz-loginfix-admin@guard.test', 'display_name', 'Loginfix Admin', 'first_name', 'Loginfix', 'last_name', 'Admin',
        'employee', jsonb_build_object('first_name', 'Loginfix', 'last_name', 'Admin', 'work_email', 'zz-loginfix-admin@guard.test',
          'title', 'Organization Administrator', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))));
  perform pg_temp.chk('0.2 the organization and its founding administrator were set up', res.err is null, coalesce(res.err, ''));
  ob := (res.result ->> 'organization_id')::bigint;

  select interface_id into v_iface_emp from admin.application_interface where application_id = v_wfo and interface_code = 'WFO_HR_EMPLOYEE';
  select interface_id into v_iface_login from admin.application_interface where application_id = v_wfo and interface_code = 'WFO_HR_EMP_LOGIN';

  insert into admin.role (role_code, role_name, organization_id, application_id, status)
  values ('ZZ_WFO_HR_LOGIN', 'WFO HR + Login (test)', ob, v_wfo, true) returning role_id into v_role_id;
  insert into admin.organization_role (organization_id, role_id, status) values (ob, v_role_id, true);
  insert into admin.role_application (role_id, application_id, status) values (v_role_id, v_wfo, true);
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_role_id, i, (select privilege_id from admin.privilege where privilege_code = 'CREATE'), 'ALLOW', true
  from unnest(array[v_iface_emp, v_iface_login]) i;

  wfo_u := pg_temp.mkuser_for('zz-loginfix-wfo@guard.test', admin_u);
  select * into res from pg_temp.run(admin_u, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object(
    'employee', jsonb_build_object('first_name', 'Wfo', 'last_name', 'Login', 'work_email', 'zz-loginfix-wfo@guard.test',
      'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date),
    'login', jsonb_build_object('mode', 'new', 'auth_user_id', wfo_u, 'login_email', 'zz-loginfix-wfo@guard.test', 'request_id', 'req-zz-loginfix-wfo@guard.test'),
    'access', jsonb_build_array(jsonb_build_object('application_id', v_wfo, 'role_id', v_role_id)))));
  perform pg_temp.chk('0.3 the WFO HR+Login persona is created', res.err is null, coalesce(res.err, ''));

  perform pg_temp.chk('0.4 that persona holds no Administration Hub interface privilege at all',
    not exists (
      select 1 from admin.user_role ur join admin.application_interface ai on ai.interface_id = ur.interface_id
      where ur.auth_user_id = wfo_u and ur.status and ai.interface_code in ('APP_USERS', 'ACCESS_CONTROL')
    ));
  insert into _ctx values ('ob', ob::text), ('wfo_u', wfo_u::text), ('wfo', v_wfo::text), ('role_hr_login', v_role_id::text);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. (a) THE FIX: the WFO-only-privileged persona creates a SECOND employee with a login, end to end
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare wfo_u uuid := pg_temp.cx('wfo_u')::uuid; v_wfo bigint := pg_temp.cx('wfo')::bigint; res record; second_u uuid;
begin
  second_u := pg_temp.mkuser_for('zz-loginfix-second@guard.test', wfo_u);
  select * into res from pg_temp.run(wfo_u, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object(
    'employee', jsonb_build_object('first_name', 'Second', 'last_name', 'Hire', 'work_email', 'zz-loginfix-second@guard.test',
      'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date),
    'login', jsonb_build_object('mode', 'new', 'auth_user_id', second_u, 'login_email', 'zz-loginfix-second@guard.test', 'request_id', 'req-zz-loginfix-second@guard.test'),
    'access', jsonb_build_array())));
  perform pg_temp.chk('1a a WFO-only-privileged caller creates an employee WITH a login end to end (was: refused via the Hub-scoped credential check)',
    res.err is null, coalesce(res.err, 'no error'));
  perform pg_temp.chk('1a.1 exactly one WFO employee was created, linked by auth_user_id',
    (select count(*) from wfo.wfo_employee where auth_user_id = second_u) = 1);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. (b) UNCHANGED: a caller with NO WFO provisioning authority is still refused
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_platform uuid; res record; bystander uuid;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  bystander := pg_temp.mkuser_for('zz-loginfix-bystander@guard.test', v_platform);
  select * into res from pg_temp.run(bystander, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object(
    'employee', jsonb_build_object('first_name', 'No', 'last_name', 'Auth', 'work_email', 'zz-loginfix-noauth@guard.test',
      'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date),
    'login', jsonb_build_object('mode', 'new', 'auth_user_id', pg_temp.mkuser_for('zz-loginfix-noauth@guard.test', bystander),
      'login_email', 'zz-loginfix-noauth@guard.test', 'request_id', 'req-zz-loginfix-noauth@guard.test'),
    'access', jsonb_build_array())));
  perform pg_temp.chk('2b a caller with no active organization/WFO authority at all is still refused (42501/28000)',
    res.err like '42501%' or res.err like '28000%', coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. (c) + (d) SOURCE-LEVEL CONFIRMATION -- lockdown, and admin.fn_can_reset_user_credentials untouched
-- ════════════════════════════════════════════════════════════════════════════
do $$
begin
  perform pg_temp.chk('3c wfo.fn_can_provision_employee_login is internal only (no client-facing role holds EXECUTE)',
    not has_function_privilege('public', 'wfo.fn_can_provision_employee_login(uuid,bigint)', 'EXECUTE')
    and not has_function_privilege('anon', 'wfo.fn_can_provision_employee_login(uuid,bigint)', 'EXECUTE')
    and not has_function_privilege('authenticated', 'wfo.fn_can_provision_employee_login(uuid,bigint)', 'EXECUTE')
    and not has_function_privilege('service_role', 'wfo.fn_can_provision_employee_login(uuid,bigint)', 'EXECUTE'));
  perform pg_temp.chk('3d admin.fn_can_reset_user_credentials still exists and still requires the Administration Hub gate for its own callers',
    to_regprocedure('admin.fn_can_reset_user_credentials(bigint)') is not null
    and (select prosrc from pg_proc where oid = 'admin.fn_can_reset_user_credentials(bigint)'::regprocedure) like '%fn_can_manage_user_organization%');
  perform pg_temp.chk('3d.1 wfo.fn_provision_employee no longer calls admin.fn_can_reset_user_credentials',
    (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure) not like '%fn_can_reset_user_credentials%');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
