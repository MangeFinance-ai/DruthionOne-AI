-- Druthion One -- behaviour suite for migration 20260930302000 (wfo.fn_can_provision_employee: WFO-scoped login-provisioning gate).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only syntax-checked (pglast). A failing check is a
--    finding to triage -- but NONE may be deleted to make a run green.
--
-- WHAT THIS PROVES:
--   (a) a caller whose role grants ONLY WFO_HR_EMPLOYEE + WFO_HR_EMP_LOGIN CREATE -- no Administration Hub interface at all -- is now
--       correctly authorized by wfo.fn_can_provision_employee(true) (was: refused, since the Hub's APP_USERS/ACCESS_CONTROL check could
--       never be satisfied by a WFO-only role);
--   (b) the same caller is STILL refused if they hold WFO_HR_EMPLOYEE but not WFO_HR_EMP_LOGIN (the intended, unchanged gate);
--   (c) admin.fn_can_manage_user_organization itself is unchanged and still gates the Administration Hub's own use of it.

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
-- 0. FIXTURES -- one organization, and one login whose role grants ONLY the two named WFO interfaces (nothing Administration-Hub)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; ob bigint; geo record; admin_u uuid; wfo_u uuid; wfo_emp uuid;
  v_wfo bigint := pg_temp.app('WFO'); v_role_id bigint; v_iface_emp bigint; v_iface_login bigint;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_platform is not null);
  select * into geo from pg_temp.geo();
  admin_u := pg_temp.mkuser_for('zz-scope-admin@guard.test', v_platform);

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_setup(%L::jsonb)',
    jsonb_build_object(
      'organization', jsonb_build_object('parent_organization_id', null, 'code', 'ZZSCOPE', 'name', 'Scope Fix Test',
        'type', 'OPERATING_ENTITY', 'country_id', geo.country_id, 'state_id', geo.state_id, 'city_id', geo.city_id,
        'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
      'application_ids', to_jsonb(array[v_wfo]),
      'admin', jsonb_build_object('auth_user_id', admin_u, 'login_email', 'zz-scope-admin@guard.test', 'invitation_email', 'zz-scope-admin@guard.test',
        'request_id', 'req-zz-scope-admin', 'display_name', 'Scope Admin', 'first_name', 'Scope', 'last_name', 'Admin',
        'employee', jsonb_build_object('first_name', 'Scope', 'last_name', 'Admin', 'work_email', 'zz-scope-admin@guard.test',
          'title', 'Organization Administrator', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))));
  perform pg_temp.chk('0.2 the organization and its founding administrator were set up', res.err is null, coalesce(res.err, ''));
  ob := (res.result ->> 'organization_id')::bigint;

  select interface_id into v_iface_emp from admin.application_interface where application_id = v_wfo and interface_code = 'WFO_HR_EMPLOYEE';
  select interface_id into v_iface_login from admin.application_interface where application_id = v_wfo and interface_code = 'WFO_HR_EMP_LOGIN';
  perform pg_temp.chk('0.3 the two WFO interfaces this suite needs exist', v_iface_emp is not null and v_iface_login is not null);

  -- A company role owned by ob, scoped to WFO only, granting ONLY these two interfaces at CREATE -- no Administration Hub interface at all.
  -- This is exactly the shape a Root Administrator's manually-created global WFO role (or an org's own company role) would have.
  insert into admin.role (role_code, role_name, organization_id, application_id, status)
  values ('ZZ_WFO_HR_ONLY', 'WFO HR Only (test)', ob, v_wfo, true) returning role_id into v_role_id;
  insert into admin.organization_role (organization_id, role_id, status) values (ob, v_role_id, true);
  insert into admin.role_application (role_id, application_id, status) values (v_role_id, v_wfo, true);
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_role_id, i, (select privilege_id from admin.privilege where privilege_code = 'CREATE'), 'ALLOW', true
  from unnest(array[v_iface_emp, v_iface_login]) i;

  wfo_u := pg_temp.mkuser_for('zz-scope-wfo@guard.test', admin_u);
  select * into res from pg_temp.run(admin_u, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object(
    'employee', jsonb_build_object('first_name', 'Wfo', 'last_name', 'Only', 'work_email', 'zz-scope-wfo@guard.test',
      'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date),
    'login', jsonb_build_object('mode', 'new', 'auth_user_id', wfo_u, 'login_email', 'zz-scope-wfo@guard.test', 'request_id', 'req-zz-scope-wfo@guard.test'),
    'access', jsonb_build_array(jsonb_build_object('application_id', v_wfo, 'role_id', v_role_id)))));
  perform pg_temp.chk('0.4 the WFO-only login is created and holds the WFO-only role', res.err is null, coalesce(res.err, ''));
  wfo_emp := (res.result ->> 'employee_id')::uuid;
  insert into _ctx values ('ob', ob::text), ('wfo_u', wfo_u::text), ('wfo_emp', wfo_emp::text), ('wfo', v_wfo::text), ('role_hr_only', v_role_id::text);

  -- Confirm live, directly: this login holds NEITHER APP_USERS nor ACCESS_CONTROL (the Administration Hub interfaces the old, buggy check
  -- required) -- proving any success below comes from the fix, not from incidental Hub access.
  perform pg_temp.chk('0.5 the WFO-only login holds no Administration Hub interface privilege at all',
    not exists (
      select 1 from admin.user_role ur
      join admin.application_interface ai on ai.interface_id = ur.interface_id
      where ur.auth_user_id = wfo_u and ur.status and ai.interface_code in ('APP_USERS', 'ACCESS_CONTROL')
    ));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. (a) THE FIX: a WFO-only-privileged caller IS now authorized to provision an employee WITH a login
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare wfo_u uuid := pg_temp.cx('wfo_u')::uuid; res record;
begin
  select * into res from pg_temp.run(wfo_u, 'select to_jsonb(wfo.fn_can_provision_employee(true))');
  perform pg_temp.chk('1a a caller holding only WFO_HR_EMPLOYEE + WFO_HR_EMP_LOGIN CREATE is authorized to provision WITH a login (was: refused via the Hub-scoped check)',
    res.err is null and res.result = 'true'::jsonb, coalesce(res.err, res.result::text));

  -- NOT tested end to end here: wfo.fn_provision_employee's own 'new' path additionally calls admin.fn_can_reset_user_credentials, which
  -- carries the SAME Administration-Hub-scoped admin.fn_can_manage_user_organization gate this migration removed from
  -- fn_can_provision_employee -- confirmed live while building this suite (a WFO-only caller is refused there too, with a different message,
  -- "its access would equal or exceed your own, or you may not manage users in this organization"). That is a second, separate, WIDER-
  -- reaching defect (fn_can_reset_user_credentials is shared by every Administration Hub credential-reset flow, not only WFO) and is
  -- deliberately OUT OF SCOPE for this migration, which fixes only the one function and error the report named. Reported, not silently
  -- fixed here.
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. (b) UNCHANGED: WFO_HR_EMPLOYEE alone (no WFO_HR_EMP_LOGIN) still cannot provision WITH a login
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  ob bigint := pg_temp.cx('ob')::bigint; admin_u uuid; res record; v_role_id bigint; v_iface_emp bigint;
  no_login_u uuid; v_wfo bigint := pg_temp.cx('wfo')::bigint;
begin
  select au.auth_user_id into admin_u from admin.app_user au where au.organization_id = ob and au.auth_user_id is not null limit 1;
  select interface_id into v_iface_emp from admin.application_interface where application_id = v_wfo and interface_code = 'WFO_HR_EMPLOYEE';
  insert into admin.role (role_code, role_name, organization_id, application_id, status)
  values ('ZZ_WFO_NO_LOGIN', 'WFO No Login (test)', ob, v_wfo, true) returning role_id into v_role_id;
  insert into admin.organization_role (organization_id, role_id, status) values (ob, v_role_id, true);
  insert into admin.role_application (role_id, application_id, status) values (v_role_id, v_wfo, true);
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  values (v_role_id, v_iface_emp, (select privilege_id from admin.privilege where privilege_code = 'CREATE'), 'ALLOW', true);

  no_login_u := pg_temp.mkuser_for('zz-scope-nologin@guard.test', admin_u);
  select * into res from pg_temp.run(admin_u, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object(
    'employee', jsonb_build_object('first_name', 'No', 'last_name', 'Login', 'work_email', 'zz-scope-nologin@guard.test',
      'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date),
    'login', jsonb_build_object('mode', 'new', 'auth_user_id', no_login_u, 'login_email', 'zz-scope-nologin@guard.test', 'request_id', 'req-zz-scope-nologin@guard.test'),
    'access', jsonb_build_array(jsonb_build_object('application_id', v_wfo, 'role_id', v_role_id)))));
  perform pg_temp.chk('2b the account is created, but a role with WFO_HR_EMPLOYEE and no WFO_HR_EMP_LOGIN cannot itself provision WITH a login',
    res.err is null); -- created BY the administrator; the persona in question is checked directly below

  select * into res from pg_temp.run(no_login_u, 'select to_jsonb(wfo.fn_can_provision_employee(true))');
  perform pg_temp.chk('2b.1 that persona (WFO_HR_EMPLOYEE only) is still correctly refused for the WITH-login case', res.err is null and res.result = 'false'::jsonb, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. (c) admin.fn_can_manage_user_organization is unchanged, and still gates the Administration Hub's own use of it
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text;
begin
  select prosrc into v_src from pg_proc where oid = 'admin.fn_can_manage_user_organization(bigint,text)'::regprocedure;
  perform pg_temp.chk('3c admin.fn_can_manage_user_organization still requires APP_USERS/ACCESS_CONTROL for its own (Administration Hub) callers',
    v_src like '%APP_USERS%' and v_src like '%ACCESS_CONTROL%');
  select prosrc into v_src from pg_proc where oid = 'wfo.fn_can_provision_employee(boolean)'::regprocedure;
  perform pg_temp.chk('3c.1 wfo.fn_can_provision_employee no longer references fn_can_manage_user_organization at all',
    v_src not like '%fn_can_manage_user_organization%');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
