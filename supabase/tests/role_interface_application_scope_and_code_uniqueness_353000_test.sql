-- Druthion One -- behaviour suite for migration 20260930353000 (fn_is_valid_role_interface's
-- cross-application guard, and admin.role's case-insensitive role_code uniqueness).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only
--    syntax-checked (pglast). A failing check is a finding to triage -- but NONE may be deleted
--    to make a run green.
--
-- WHAT THIS PROVES:
--   (a) fn_is_valid_role_interface now requires ai.application_id = r.application_id, for BOTH a
--       global role and an organization-owned one;
--   (b) a GLOBAL role (e.g. WFO_ADMIN, application_id = WFO) is REJECTED for an interface
--       belonging to a different application (MFIN) -- the exact gap this migration closes, which
--       the pre-image body never checked for a global role at all ("structural validity only");
--   (c) an ORGANIZATION-OWNED role is likewise rejected cross-application, and still accepted for
--       its own application (the pre-existing provisioning/role_application checks are unweakened);
--   (d) fn_save_role_grants (the RPC behind ApplicationGrantMatrix.tsx) refuses end-to-end when
--       asked to grant a cross-application interface to a global role;
--   (e) admin.role.role_code is case-insensitively unique -- a second WFO_ADMIN/wfo_admin/Wfo_Admin
--       cannot be created, closing the gap that let RoleForm's plain-insert global-role path
--       (unlike fn_create_role_and_assign, which already checked this itself) create a silent
--       duplicate.

begin;

create temporary table _t (name text, passed boolean, detail text) on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;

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
-- SRC-01: structural checks
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_definition text;
begin
  perform pg_temp.chk('SRC-01a fn_is_valid_role_interface exists', to_regprocedure('admin.fn_is_valid_role_interface(bigint,bigint)') is not null);
  v_definition := pg_get_functiondef('admin.fn_is_valid_role_interface(bigint,bigint)'::regprocedure);
  perform pg_temp.chk('SRC-01b requires the interface''s application to match the role''s own', v_definition like '%ai.application_id = r.application_id%');
  perform pg_temp.chk('SRC-01c the global-role branch is unweakened', v_definition like '%r.organization_id IS NULL%');
  perform pg_temp.chk('SRC-01d the organization-owned branch''s provisioning check is unweakened', v_definition like '%admin.organization_application oa%');
  perform pg_temp.chk('SRC-01e the organization-owned branch''s role_application check is unweakened', v_definition like '%admin.role_application ra%');

  perform pg_temp.chk('SRC-02 role_code_normalized_unique index exists on admin.role',
    exists (select 1 from pg_indexes where schemaname = 'admin' and tablename = 'role' and indexname = 'role_code_normalized_unique'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- FIXTURE -- one tenant organization holding both WFO and MFIN, one WFO-scoped organization-owned
-- role, and the platform's pre-existing global WFO_ADMIN role (application_id = WFO).
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; geo record; ob bigint; v_root bigint; v_wfo bigint; v_mfin bigint;
  org_admin_auth uuid;
  v_wfo_admin_role bigint;
  v_wfo_iface bigint; v_mfin_iface bigint;
  v_custom_role_id bigint;
  v_dupe_err text;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('FX-00 a confirmed platform administrator exists to act as', v_platform is not null);

  select * into geo from pg_temp.geo();
  select application_id into v_root from admin.application where application_code = 'ROOT';
  select application_id into v_wfo from admin.application where application_code = 'WFO';
  select application_id into v_mfin from admin.application where application_code = 'MFIN';
  select role_id into v_wfo_admin_role from admin.role where role_code = 'WFO_ADMIN' and organization_id is null;
  perform pg_temp.chk('FX-01 the global WFO_ADMIN role template exists', v_wfo_admin_role is not null);
  select interface_id into v_wfo_iface from admin.application_interface where application_id = v_wfo and status = true limit 1;
  select interface_id into v_mfin_iface from admin.application_interface where application_id = v_mfin and status = true limit 1;
  perform pg_temp.chk('FX-02 a WFO interface and an MFIN interface both exist to test against', v_wfo_iface is not null and v_mfin_iface is not null);

  org_admin_auth := pg_temp.mkuser_for('zz-role-scope-orgadmin@guard.test', v_platform);
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_setup(%L::jsonb)',
    jsonb_build_object(
      'organization', jsonb_build_object('parent_organization_id', null, 'code', 'ZZROLESCOPE', 'name', 'Role Scope Test Co',
        'type', 'OPERATING_ENTITY', 'country_id', geo.country_id, 'state_id', geo.state_id, 'city_id', geo.city_id,
        'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
      'application_ids', to_jsonb(array[v_root, v_wfo, v_mfin]),
      'admin', jsonb_build_object('auth_user_id', org_admin_auth, 'login_email', 'zz-role-scope-orgadmin@guard.test',
        'invitation_email', 'zz-role-scope-orgadmin@guard.test', 'request_id', 'req-zz-role-scope-orgadmin@guard.test',
        'display_name', 'RoleScope OrgAdmin', 'first_name', 'RoleScope', 'last_name', 'OrgAdmin',
        'employee', jsonb_build_object('first_name', 'RoleScope', 'last_name', 'OrgAdmin', 'work_email', 'zz-role-scope-orgadmin@guard.test',
          'title', 'Organization Administrator', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))));
  perform pg_temp.chk('FX-03 the organization and its founding administrator were set up', res.err is null, coalesce(res.err, ''));
  ob := (res.result ->> 'organization_id')::bigint;

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-01: the GLOBAL WFO_ADMIN role -- the exact defect this migration closes.
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.chk('BEHAV-01.1 WFO_ADMIN validates against its OWN application''s interface',
    admin.fn_is_valid_role_interface(v_wfo_admin_role, v_wfo_iface));
  perform pg_temp.chk('BEHAV-01.2 WFO_ADMIN (global, WFO) is REJECTED for an MFIN interface -- was previously accepted ("structural validity only")',
    not admin.fn_is_valid_role_interface(v_wfo_admin_role, v_mfin_iface));

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-02: an ORGANIZATION-OWNED role, created for WFO in the test tenant.
  -- ══════════════════════════════════════════════════════════════════════════
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_create_role_and_assign(%s, %s, %L, %L, null, %L::jsonb, null)',
    ob, v_wfo, 'ZZ_ROLESCOPE_WFO_ROLE', 'Role Scope WFO Role', '[]'));
  perform pg_temp.chk('BEHAV-02.0 the organization-owned WFO role was created', res.err is null, coalesce(res.err, ''));
  v_custom_role_id := (res.result ->> 'role_id')::bigint;

  perform pg_temp.chk('BEHAV-02.1 the organization-owned WFO role validates against its own application''s interface',
    admin.fn_is_valid_role_interface(v_custom_role_id, v_wfo_iface));
  perform pg_temp.chk('BEHAV-02.2 the organization-owned WFO role is REJECTED for an MFIN interface, even though MFIN is provisioned to the same organization',
    not admin.fn_is_valid_role_interface(v_custom_role_id, v_mfin_iface));

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-03: fn_save_role_grants end-to-end -- the actual RPC ApplicationGrantMatrix.tsx calls.
  -- ══════════════════════════════════════════════════════════════════════════
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_save_role_grants(%s, %L::jsonb, null)',
    v_custom_role_id,
    jsonb_build_array(jsonb_build_object('interface_id', v_mfin_iface, 'privilege_id', (select privilege_id from admin.privilege where privilege_code = 'READ')))));
  perform pg_temp.chk('BEHAV-03 fn_save_role_grants refuses an MFIN interface grant on a WFO-owned role',
    res.err is not null and res.err ilike '%cannot be granted%', coalesce(res.err, 'no error raised'));

  -- Regression guard: the SAME call with the role's own application's interface still succeeds.
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_save_role_grants(%s, %L::jsonb, null)',
    v_custom_role_id,
    jsonb_build_array(jsonb_build_object('interface_id', v_wfo_iface, 'privilege_id', (select privilege_id from admin.privilege where privilege_code = 'READ')))));
  perform pg_temp.chk('BEHAV-04 fn_save_role_grants still succeeds for the role''s own application (unweakened)', res.err is null, coalesce(res.err, ''));

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-05: role_code uniqueness, case-insensitive, platform-wide.
  -- ══════════════════════════════════════════════════════════════════════════
  begin
    insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
    values ('wfo_admin', 'Duplicate WFO Admin (lowercase)', null, null, v_wfo, true);
    v_dupe_err := null;
  exception when unique_violation then
    v_dupe_err := sqlstate;
  end;
  perform pg_temp.chk('BEHAV-05 a case-insensitive duplicate of WFO_ADMIN (''wfo_admin'') is rejected with 23505',
    v_dupe_err = '23505', coalesce(v_dupe_err, 'insert succeeded -- no exception raised'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- REPORT
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_total int; v_passed int; v_failed int; r record;
begin
  select count(*), count(*) filter (where passed) into v_total, v_passed from _t;
  v_failed := v_total - v_passed;
  raise notice '==================================================================';
  raise notice 'role_interface_application_scope_and_code_uniqueness_353000_test: % / % passed', v_passed, v_total;
  raise notice '==================================================================';
  if v_failed > 0 then
    for r in select * from _t where not passed order by name loop
      raise notice 'FAILED: % -- %', r.name, r.detail;
    end loop;
  end if;
end $$;

rollback;
