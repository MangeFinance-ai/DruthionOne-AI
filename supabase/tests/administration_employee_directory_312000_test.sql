-- Druthion One -- behaviour suite for migration 20260930312000 (admin.fn_administration_employee_directory),
-- as extended by this task's governance role filter.
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only
--    syntax-checked (pglast). A failing check is a finding to triage -- but NONE may be deleted
--    to make a run green. Requires 20260930100000, 20260930310000 and 20260930311000 to have
--    already run (fn_has_interface_privilege_in_org_or_ancestor, wfo.wfo_employee_backfill_log).
--
-- WHAT THIS PROVES:
--   (a) the directory is sourced from wfo.wfo_employee, scoped to the active organization's
--       authorized subtree, and executable only by authenticated;
--   (b) NEW: a System Administrator viewing the provider organization sees the global System
--       Administrator (their own employee row, qualifying via the global ADMIN anchor) AND an
--       Organization Administrator of a tenant in the authorized subtree;
--   (c) NEW: an ordinary employee with no ADMIN/ORG_ADMIN grant -- and one who holds only an
--       unrelated role (e.g. WFO_ADMIN) -- is EXCLUDED, even though they are in the same
--       authorized scope and would previously have appeared;
--   (d) NEW: an employee with no login at all (auth_user_id is null) is excluded outright;
--   (e) the role filter is joined through auth_user_id, never employee_id or the legacy
--       app_user_id bridge.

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

create function pg_temp.set_context(p_auth uuid, p_org bigint, p_app bigint) returns void language sql as $$
  update admin.user_context set active_organization_id = p_org, active_application_id = p_app where auth_user_id = p_auth
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- SRC-01: structural checks (carried over from the pre-fix version, still true after this fix)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_definition text;
begin
  perform pg_temp.chk('SRC-01a directory function exists', to_regprocedure('admin.fn_administration_employee_directory()') is not null);
  v_definition := pg_get_functiondef('admin.fn_administration_employee_directory()'::regprocedure);
  perform pg_temp.chk('SRC-01b sourced from wfo.wfo_employee', v_definition like '%from wfo.wfo_employee e%');
  perform pg_temp.chk('SRC-01c active-organization hierarchy scope present', v_definition like '%fn_authorized_organizations%' and v_definition like '%v_active_organization_id%');
  perform pg_temp.chk('SRC-01d APP_USERS authorization gate present', v_definition like '%fn_has_interface_privilege_in_org_or_ancestor%');
  perform pg_temp.chk('SRC-01e not executable by public/anon/service_role',
    not has_function_privilege('public', 'admin.fn_administration_employee_directory()', 'EXECUTE')
    and not has_function_privilege('anon', 'admin.fn_administration_employee_directory()', 'EXECUTE')
    and not has_function_privilege('service_role', 'admin.fn_administration_employee_directory()', 'EXECUTE'));

  -- NEW: application-entitlement filter.
  perform pg_temp.chk('SRC-03a reuses the existing effective entitlement oracle', v_definition like '%admin.fn_effective_organization_application(%');
  perform pg_temp.chk('SRC-03b active application resolved from admin.user_context, not a parameter', v_definition like '%uc.active_application_id%');

  -- NEW: the governance role filter.
  perform pg_temp.chk('SRC-02a role filter restricts to ADMIN/ORG_ADMIN', v_definition like '%role_code in (''ADMIN'', ''ORG_ADMIN'')%');
  perform pg_temp.chk('SRC-02b role filter joined through auth_user_id', v_definition like '%ur.auth_user_id = e.auth_user_id%');
  perform pg_temp.chk('SRC-02c role filter never keys on employee_id', v_definition not like '%ur.employee_id%');
  perform pg_temp.chk('SRC-02d role filter requires an ACTIVE role definition', v_definition like '%r.status = true%');
  perform pg_temp.chk('SRC-02e role filter requires the GLOBAL seeded template, never an organization-owned one', v_definition like '%r.organization_id is null%');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- FIXTURE -- one tenant organization with three employees: its Organization Administrator
-- (qualifies), an ordinary WFO_ADMIN-only employee (does NOT qualify -- a real, non-trivial role,
-- just not ADMIN/ORG_ADMIN), and a no-login employee (does NOT qualify, no auth_user_id at all).
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; geo record; ob bigint; v_root bigint; v_wfo bigint;
  org_admin_auth uuid; ordinary_auth uuid; wfo_admin_role bigint; ordinary_emp uuid; nologin_emp uuid;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('FX-01.0 a confirmed platform administrator exists to act as', v_platform is not null);

  select * into geo from pg_temp.geo();
  select application_id into v_root from admin.application where application_code = 'ROOT';
  select application_id into v_wfo from admin.application where application_code = 'WFO';

  org_admin_auth := pg_temp.mkuser_for('zz-directory-orgadmin@guard.test', v_platform);

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_setup(%L::jsonb)',
    jsonb_build_object(
      'organization', jsonb_build_object('parent_organization_id', null, 'code', 'ZZDIRTEST', 'name', 'Directory Test Co',
        'type', 'OPERATING_ENTITY', 'country_id', geo.country_id, 'state_id', geo.state_id, 'city_id', geo.city_id,
        'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
      'application_ids', to_jsonb(array[v_root, v_wfo]),
      'admin', jsonb_build_object('auth_user_id', org_admin_auth, 'login_email', 'zz-directory-orgadmin@guard.test',
        'invitation_email', 'zz-directory-orgadmin@guard.test', 'request_id', 'req-zz-directory-orgadmin@guard.test',
        'display_name', 'Directory OrgAdmin', 'first_name', 'Directory', 'last_name', 'OrgAdmin',
        'employee', jsonb_build_object('first_name', 'Directory', 'last_name', 'OrgAdmin', 'work_email', 'zz-directory-orgadmin@guard.test',
          'title', 'Organization Administrator', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))));
  perform pg_temp.chk('FX-01.1 the organization and its founding administrator were set up', res.err is null, coalesce(res.err, ''));
  ob := (res.result ->> 'organization_id')::bigint;

  -- An ordinary employee who holds a REAL role (WFO_ADMIN), just not ADMIN/ORG_ADMIN.
  ordinary_auth := pg_temp.mkuser_for('zz-directory-ordinary@guard.test', v_platform);
  ordinary_emp := wfo.fn_create_employee_record(ob, ordinary_auth, null,
    jsonb_build_object('first_name', 'Ordinary', 'last_name', 'Employee', 'work_email', 'zz-directory-ordinary@guard.test',
      'title', 'Workforce Lead', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));
  select role_id into wfo_admin_role from admin.role where role_code = 'WFO_ADMIN' and organization_id is null;
  perform pg_temp.chk('FX-01.2 the WFO_ADMIN role template exists', wfo_admin_role is not null);
  insert into admin.user_organization (user_id, auth_user_id, organization_id, is_primary, status)
  values ((select user_id from admin.app_user where auth_user_id = org_admin_auth), ordinary_auth, ob, false, true)
  on conflict do nothing;
  -- Grant WFO_ADMIN directly via user_role (bypassing fn_assign_access's own membership/app_user
  -- requirements, which are not this test's concern) so this employee has a REAL, non-trivial
  -- role that is still not ADMIN/ORG_ADMIN -- proving the filter is role-SPECIFIC, not "any role".
  insert into admin.user_role (user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by, assigned_by_auth_user_id)
  select (select user_id from admin.app_user where auth_user_id = org_admin_auth), ordinary_auth, wfo_admin_role, ob,
         ai.application_id, ai.module_id, ai.interface_id, true, null, v_platform
  from admin.application_interface ai where ai.application_id = v_wfo and ai.status = true limit 1;

  -- An employee with NO login at all.
  nologin_emp := wfo.fn_create_employee_record(ob, null, null,
    jsonb_build_object('first_name', 'NoLogin', 'last_name', 'Employee', 'work_email', 'zz-directory-nologin@guard.test',
      'title', 'Intern', 'employment_type', 'intern', 'employment_status', 'active', 'hire_date', current_date));

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-01: viewed as the platform System Administrator
  -- ══════════════════════════════════════════════════════════════════════════
  -- Explicit, not assumed: the new application-entitlement filter needs a real active_application_id.
  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_root);
  select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from admin.fn_administration_employee_directory() t');
  perform pg_temp.chk('BEHAV-01.0 the call succeeds for the System Administrator', res.err is null, coalesce(res.err, ''));

  perform pg_temp.chk('BEHAV-01.1 the Organization Administrator of the test org appears',
    res.result @> jsonb_build_array(jsonb_build_object('auth_user_id', org_admin_auth::text))
    or exists (select 1 from jsonb_array_elements(res.result) e where (e ->> 'auth_user_id') = org_admin_auth::text));

  perform pg_temp.chk('BEHAV-01.2 the WFO_ADMIN-only ordinary employee does NOT appear',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = ordinary_auth::text));

  perform pg_temp.chk('BEHAV-01.3 the no-login employee does NOT appear',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'employee_id') = nologin_emp::text));

  perform pg_temp.chk('BEHAV-01.4 the global System Administrator (the viewer''s own employee row) appears',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = v_platform::text));

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-02: viewed as the tenant's own Organization Administrator (their own org + descendants,
  -- not the whole platform)
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(org_admin_auth, ob, v_root);
  select * into res from pg_temp.run(org_admin_auth, 'select jsonb_agg(to_jsonb(t)) from admin.fn_administration_employee_directory() t');
  perform pg_temp.chk('BEHAV-02.0 the call succeeds for the tenant Organization Administrator', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-02.1 they see themselves',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = org_admin_auth::text));
  perform pg_temp.chk('BEHAV-02.2 the WFO_ADMIN-only ordinary employee still does not appear for this viewer either',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = ordinary_auth::text));

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-03: application entitlement -- revoke ROOT from Directory Test Co, the tenant's own
  -- administrator must vanish from THIS (ROOT-scoped) directory even though nothing about their
  -- role changed.
  -- ══════════════════════════════════════════════════════════════════════════
  update admin.organization_application set status = false where organization_id = ob and application_id = v_root;
  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_root);
  select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from admin.fn_administration_employee_directory() t');
  perform pg_temp.chk('BEHAV-03.0 the call still succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-03.1 the tenant administrator is excluded once their organization loses ROOT entitlement',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = org_admin_auth::text));
  perform pg_temp.chk('BEHAV-03.2 the System Administrator (provider organization, unaffected) still appears',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = v_platform::text));
  -- Restore, in case anything downstream in a future test run depends on it.
  update admin.organization_application set status = true where organization_id = ob and application_id = v_root;

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-04: an INACTIVE ORG_ADMIN grant does not qualify.
  -- ══════════════════════════════════════════════════════════════════════════
  update admin.user_role set status = false
  where auth_user_id = org_admin_auth and organization_id = ob
    and role_id = (select role_id from admin.role where role_code = 'ORG_ADMIN' and organization_id is null);
  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_root);
  select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from admin.fn_administration_employee_directory() t');
  perform pg_temp.chk('BEHAV-04.0 the call still succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-04.1 an INACTIVE ORG_ADMIN grant does not qualify the employee',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = org_admin_auth::text));
  update admin.user_role set status = true
  where auth_user_id = org_admin_auth and organization_id = ob
    and role_id = (select role_id from admin.role where role_code = 'ORG_ADMIN' and organization_id is null);

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-05: an ORGANIZATION-OWNED custom role reusing the 'ORG_ADMIN' code string (bespoke,
  -- tenant-scoped -- role.organization_id IS NOT NULL, never the global seeded template) must not
  -- qualify an employee who holds only that.
  -- ══════════════════════════════════════════════════════════════════════════
  declare
    fake_org_admin_role bigint; lookalike_auth uuid; lookalike_emp uuid;
  begin
    insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
    values ('ORG_ADMIN', 'Look-alike role, organization-owned', 'Deliberately reuses the ORG_ADMIN code string to prove the global-template filter.', ob, v_root, true)
    returning role_id into fake_org_admin_role;

    lookalike_auth := pg_temp.mkuser_for('zz-directory-lookalike@guard.test', v_platform);
    lookalike_emp := wfo.fn_create_employee_record(ob, lookalike_auth, null,
      jsonb_build_object('first_name', 'Lookalike', 'last_name', 'RoleHolder', 'work_email', 'zz-directory-lookalike@guard.test',
        'title', 'Not Actually An Admin', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));
    insert into admin.user_role (user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by, assigned_by_auth_user_id)
    select null, lookalike_auth, fake_org_admin_role, ob, ai.application_id, ai.module_id, ai.interface_id, true, null, v_platform
    from admin.application_interface ai where ai.application_id = v_root and ai.status = true limit 1;

    perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_root);
    select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from admin.fn_administration_employee_directory() t');
    perform pg_temp.chk('BEHAV-05.0 the call still succeeds', res.err is null, coalesce(res.err, ''));
    perform pg_temp.chk('BEHAV-05.1 an organization-owned role reusing the ORG_ADMIN code does NOT qualify',
      not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = lookalike_auth::text));
  end;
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
  raise notice 'administration_employee_directory_312000_test: % / % passed', v_passed, v_total;
  raise notice '==================================================================';
  if v_failed > 0 then
    for r in select * from _t where not passed order by name loop
      raise notice 'FAILED: % -- %', r.name, r.detail;
    end loop;
  end if;
end $$;

rollback;
