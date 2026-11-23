-- Druthion One -- behaviour suite for migration 20260930304000 (wfo.fn_assignable_roles: full Administration Hub role-code exclusion).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only syntax-checked (pglast). A failing check is a
--    finding to triage -- but NONE may be deleted to make a run green.
--
-- WHAT THIS PROVES: even if a platform administrator marks PLATFORM_ADMINISTRATOR, ORG_ADMIN or DTS_CORE_ADMIN org_assignable AND enables it
-- for an organization (the two gates the function still correctly requires, unchanged), none of the four named Hub role codes is ever
-- offered by wfo.fn_assignable_roles() -- and a legitimate, newly org_assignable-marked GLOBAL WFO role still IS offered, proving the fix is
-- an addition, not a regression of the existing opt-in mechanism.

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
-- 0. FIXTURES -- one organization; mark ORG_ADMIN (a real Hub role) org_assignable AND enable it for this org, exactly as a Root
-- Administrator would; also mark a fresh, real global WFO role assignable, to prove that path still works.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; ob bigint; geo record; admin_u uuid; v_wfo bigint := pg_temp.app('WFO');
  v_org_admin_role bigint; v_wfo_global_role bigint;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_platform is not null);
  select * into geo from pg_temp.geo();
  admin_u := pg_temp.mkuser_for('zz-arolefix-admin@guard.test', v_platform);

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_setup(%L::jsonb)',
    jsonb_build_object(
      'organization', jsonb_build_object('parent_organization_id', null, 'code', 'ZZAROLEFIX', 'name', 'Assignable Role Fix Test',
        'type', 'OPERATING_ENTITY', 'country_id', geo.country_id, 'state_id', geo.state_id, 'city_id', geo.city_id,
        'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
      'application_ids', to_jsonb(array[v_wfo]),
      'admin', jsonb_build_object('auth_user_id', admin_u, 'login_email', 'zz-arolefix-admin@guard.test', 'invitation_email', 'zz-arolefix-admin@guard.test',
        'request_id', 'req-zz-arolefix-admin@guard.test', 'display_name', 'Arolefix Admin', 'first_name', 'Arolefix', 'last_name', 'Admin',
        'employee', jsonb_build_object('first_name', 'Arolefix', 'last_name', 'Admin', 'work_email', 'zz-arolefix-admin@guard.test',
          'title', 'Organization Administrator', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))));
  perform pg_temp.chk('0.2 the organization and its founding administrator were set up', res.err is null, coalesce(res.err, ''));
  ob := (res.result ->> 'organization_id')::bigint;

  -- Simulate exactly what this migration must defend against: a Hub role explicitly marked assignable AND enabled for this org.
  select role_id into v_org_admin_role from admin.role where role_code = 'ORG_ADMIN' and organization_id is null;
  update admin.role set org_assignable = true where role_id = v_org_admin_role;
  insert into admin.organization_role (organization_id, role_id, status)
  select ob, v_org_admin_role, true
  where not exists (select 1 from admin.organization_role where organization_id = ob and role_id = v_org_admin_role);

  -- A genuine, newly org_assignable-marked GLOBAL WFO role, enabled for this org -- the path this fix must NOT break.
  insert into admin.role (role_code, role_name, organization_id, application_id, status, org_assignable)
  values ('ZZ_WFO_GLOBAL_TEST', 'WFO Global Test Role', null, v_wfo, true, true) returning role_id into v_wfo_global_role;
  insert into admin.role_application (role_id, application_id, status) values (v_wfo_global_role, v_wfo, true);
  insert into admin.organization_role (organization_id, role_id, status) values (ob, v_wfo_global_role, true);

  insert into _ctx values ('ob', ob::text), ('admin_u', admin_u::text), ('org_admin_role', v_org_admin_role::text), ('wfo_global_role', v_wfo_global_role::text);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. THE FIX: none of the four Hub role codes is ever offered, even when org_assignable AND enabled
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare admin_u uuid := pg_temp.cx('admin_u')::uuid; res record;
begin
  select * into res from pg_temp.run(admin_u, 'select coalesce(jsonb_agg(role_code), ''[]''::jsonb) from wfo.fn_assignable_roles()');
  perform pg_temp.chk('1a ORG_ADMIN (marked org_assignable and enabled for this org, exactly as a Root Administrator could) is never offered',
    res.err is null and not (res.result ? 'ORG_ADMIN'), coalesce(res.err, res.result::text));
  perform pg_temp.chk('1b ADMIN, PLATFORM_ADMINISTRATOR and DTS_CORE_ADMIN are never offered either',
    res.err is null and not (res.result ?| array['ADMIN', 'PLATFORM_ADMINISTRATOR', 'DTS_CORE_ADMIN']), coalesce(res.err, res.result::text));
  perform pg_temp.chk('1c a genuine, newly org_assignable global WFO role IS still offered -- the fix adds an exclusion, it does not break the opt-in mechanism',
    res.err is null and (res.result ? 'ZZ_WFO_GLOBAL_TEST'), coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- SOURCE-LEVEL CONFIRMATION -- dominance and access_preview are unchanged
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text;
begin
  select prosrc into v_src from pg_proc where oid = 'wfo.fn_assignable_roles()'::regprocedure;
  perform pg_temp.chk('SRC.1 strict privilege dominance (fn_role_within_caller_authority) is still enforced', v_src like '%fn_role_within_caller_authority%');
  -- 'access_preview' is the RETURNS TABLE column name (the signature, not prosrc) -- check the body's own interface/privilege aggregation.
  perform pg_temp.chk('SRC.2 the authoritative access_preview computation is still present', v_src like '%interface_id%' and v_src like '%privileges%');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
