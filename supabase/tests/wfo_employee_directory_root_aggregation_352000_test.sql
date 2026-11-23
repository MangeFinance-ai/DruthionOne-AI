-- Druthion One -- behaviour suite for migration 20260930352000 (wfo.fn_employee_directory: one
-- server-authoritative WFO employee directory, root aggregation vs. existing tenant behavior).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only
--    syntax-checked (pglast). A failing check is a finding to triage -- but NONE may be deleted
--    to make a run green.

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
  insert into admin.user_context (user_id, auth_user_id, active_organization_id, active_application_id)
  values (admin.fn_legacy_user_id_for(p_auth), p_auth, p_org, p_app)
  on conflict (auth_user_id) do update set active_organization_id = excluded.active_organization_id, active_application_id = excluded.active_application_id
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- SRC-01: structural checks
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text;
begin
  perform pg_temp.chk('SRC-01a function exists', to_regprocedure('wfo.fn_employee_directory()') is not null);
  v_src := pg_get_functiondef('wfo.fn_employee_directory()'::regprocedure);
  perform pg_temp.chk('SRC-01b takes no parameters (nothing to craft)', v_src like '%fn_employee_directory()%RETURNS TABLE%' or v_src like '%FUNCTION wfo.fn_employee_directory()%');
  perform pg_temp.chk('SRC-01c org/app resolved from admin.user_context, not a parameter',
    v_src like '%uc.active_organization_id, uc.active_application_id%');
  perform pg_temp.chk('SRC-01d reuses the existing effective entitlement oracle', v_src like '%admin.fn_effective_organization_application(%');
  perform pg_temp.chk('SRC-01e role qualification uses EXISTS, not a JOIN, against admin.user_role', v_src like '%exists (%from admin.user_role ur%');
  perform pg_temp.chk('SRC-01f not executable by anon/service_role',
    not has_function_privilege('anon', 'wfo.fn_employee_directory()', 'EXECUTE')
    and not has_function_privilege('service_role', 'wfo.fn_employee_directory()', 'EXECUTE'));
  -- Corrections: root authority is never inferred from active organization or interface privilege alone.
  perform pg_temp.chk('SRC-02a root branch requires confirmed-administrator status, not just the provider organization',
    v_src like '%v_active_org = v_provider and admin.fn_user_holds_admin_role(v_caller)%');
  perform pg_temp.chk('SRC-02b role qualification requires an ACTIVE role definition', v_src like '%r.status = true%');
  perform pg_temp.chk('SRC-02c role qualification requires the GLOBAL seeded template, never an organization-owned one', v_src like '%r.organization_id is null%');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- FIXTURE -- Druthion Platform Operations (provider) as parent, "Directory WFO Test Co" as a
-- provider-child tenant with 4 employees: its ORG_ADMIN (Shiva-equivalent), a CEO with no role at
-- all, a WFO_ADMIN-only employee, and the ORG_ADMIN's role deliberately materialized as multiple
-- DUPLICATE interface-level user_role rows (exactly the live 20260930351000 scenario).
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; geo record; ob bigint; v_root bigint; v_wfo bigint;
  org_admin_auth uuid; ceo_auth uuid; wfo_only_auth uuid; wfo_admin_role bigint; org_admin_role bigint;
  v_org_admin_uid bigint; v_iface record; v_dup_count int;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('FX-01.0 a confirmed platform administrator exists to act as', v_platform is not null);

  select * into geo from pg_temp.geo();
  select application_id into v_root from admin.application where application_code = 'ROOT';
  select application_id into v_wfo from admin.application where application_code = 'WFO';

  org_admin_auth := pg_temp.mkuser_for('zz-wfodir-orgadmin@guard.test', v_platform);

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_setup(%L::jsonb)',
    jsonb_build_object(
      'organization', jsonb_build_object('parent_organization_id', null, 'code', 'ZZWFODIR', 'name', 'Directory WFO Test Co',
        'type', 'OPERATING_ENTITY', 'country_id', geo.country_id, 'state_id', geo.state_id, 'city_id', geo.city_id,
        'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
      'application_ids', to_jsonb(array[v_root, v_wfo]),
      'admin', jsonb_build_object('auth_user_id', org_admin_auth, 'login_email', 'zz-wfodir-orgadmin@guard.test',
        'invitation_email', 'zz-wfodir-orgadmin@guard.test', 'request_id', 'req-zz-wfodir-orgadmin@guard.test',
        'display_name', 'WfoDir OrgAdmin', 'first_name', 'WfoDir', 'last_name', 'OrgAdmin',
        'employee', jsonb_build_object('first_name', 'WfoDir', 'last_name', 'OrgAdmin', 'work_email', 'zz-wfodir-orgadmin@guard.test',
          'title', 'Organization Administrator', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))));
  perform pg_temp.chk('FX-01.1 the organization and its founding administrator were set up', res.err is null, coalesce(res.err, ''));
  ob := (res.result ->> 'organization_id')::bigint;

  select ur.user_id, ur.role_id into v_org_admin_uid, org_admin_role
  from admin.user_role ur where ur.auth_user_id = org_admin_auth and ur.organization_id = ob
    and ur.role_id = (select role_id from admin.role where role_code = 'ORG_ADMIN' and organization_id is null)
  limit 1;

  -- Deliberately duplicate ONE of the ORG_ADMIN's interface-level rows, exactly like the live
  -- 20260930351000 scenario -- proves the directory still returns Shiva-equivalent exactly once.
  select interface_id into v_iface from admin.user_role where auth_user_id = org_admin_auth and organization_id = ob and role_id = org_admin_role limit 1;
  insert into admin.user_role (user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by, assigned_by_auth_user_id)
  select user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by, assigned_by_auth_user_id
  from admin.user_role where auth_user_id = org_admin_auth and organization_id = ob and role_id = org_admin_role and interface_id = v_iface.interface_id;
  select count(*) into v_dup_count from admin.user_role where auth_user_id = org_admin_auth and organization_id = ob and interface_id = v_iface.interface_id and status = true;
  perform pg_temp.chk('FX-01.2 the duplicate fixture row was actually created', v_dup_count > 1, v_dup_count::text);

  -- A CEO with no role at all.
  ceo_auth := pg_temp.mkuser_for('zz-wfodir-ceo@guard.test', v_platform);
  perform wfo.fn_create_employee_record(ob, ceo_auth, null,
    jsonb_build_object('first_name', 'Ceo', 'last_name', 'NoRole', 'work_email', 'zz-wfodir-ceo@guard.test',
      'title', 'Chief Executive Officer', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));

  -- A WFO_ADMIN-only employee (a real, non-trivial role, just not ADMIN/ORG_ADMIN).
  wfo_only_auth := pg_temp.mkuser_for('zz-wfodir-wfoadmin@guard.test', v_platform);
  perform wfo.fn_create_employee_record(ob, wfo_only_auth, null,
    jsonb_build_object('first_name', 'Wfo', 'last_name', 'AdminOnly', 'work_email', 'zz-wfodir-wfoadmin@guard.test',
      'title', 'Workforce Lead', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));
  select role_id into wfo_admin_role from admin.role where role_code = 'WFO_ADMIN' and organization_id is null;
  insert into admin.user_role (user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by, assigned_by_auth_user_id)
  select v_org_admin_uid, wfo_only_auth, wfo_admin_role, ob, ai.application_id, ai.module_id, ai.interface_id, true, null, v_platform
  from admin.application_interface ai where ai.application_id = v_wfo and ai.status = true limit 1;

  -- ══════════════════════════════════════════════════════════════════════════
  -- TEST 1: Platform root + WFO selected
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_wfo);
  select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from wfo.fn_employee_directory() t');
  perform pg_temp.chk('T1.0 the call succeeds for the System Administrator with WFO active', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('T1.1 the System Administrator appears',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = v_platform::text));
  perform pg_temp.chk('T1.2 Shiva-equivalent (ORG_ADMIN) appears',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = org_admin_auth::text));
  perform pg_temp.chk('T1.3 Shiva-equivalent''s organization_id is Directory WFO Test Co, not the provider',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = org_admin_auth::text and (e ->> 'organization_id')::bigint = ob));
  perform pg_temp.chk('T1.4 Shiva-equivalent appears EXACTLY ONCE despite the duplicate interface-level row',
    (select count(*) from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = org_admin_auth::text) = 1);
  perform pg_temp.chk('T1.5 the CEO with no role is excluded',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = ceo_auth::text));
  perform pg_temp.chk('T1.6 the WFO_ADMIN-only employee is excluded',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = wfo_only_auth::text));

  -- ══════════════════════════════════════════════════════════════════════════
  -- TEST 2: Platform root + Administration Hub (ROOT) selected
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_root);
  select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from wfo.fn_employee_directory() t');
  perform pg_temp.chk('T2.0 the call succeeds with ROOT active', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('T2.1 the System Administrator appears', exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = v_platform::text));
  perform pg_temp.chk('T2.2 Shiva-equivalent appears (Directory WFO Test Co also has ROOT provisioned)',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = org_admin_auth::text));
  perform pg_temp.chk('T2.3 the same exclusions still hold',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') in (ceo_auth::text, wfo_only_auth::text)));

  -- ══════════════════════════════════════════════════════════════════════════
  -- TEST 3: application entitlement -- revoke WFO from the tenant, Shiva-equivalent must vanish
  -- from the WFO-scoped root directory but the org itself stays otherwise untouched
  -- ══════════════════════════════════════════════════════════════════════════
  update admin.organization_application set status = false where organization_id = ob and application_id = v_wfo;
  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_wfo);
  select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from wfo.fn_employee_directory() t');
  perform pg_temp.chk('T3.0 the call still succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('T3.1 Shiva-equivalent is excluded once her organization loses WFO entitlement',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = org_admin_auth::text));
  -- Restore for the remaining tests.
  update admin.organization_application set status = true where organization_id = ob and application_id = v_wfo;

  -- ══════════════════════════════════════════════════════════════════════════
  -- TEST 4: tenant active organization -- Directory WFO Test Co itself active (not the provider)
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(org_admin_auth, ob, v_wfo);
  select * into res from pg_temp.run(org_admin_auth, 'select jsonb_agg(to_jsonb(t)) from wfo.fn_employee_directory() t');
  perform pg_temp.chk('T4.0 the call succeeds for the tenant administrator', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('T4.1 the CEO (ordinary employee) is now visible -- tenant view is NOT role-filtered',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = ceo_auth::text));
  perform pg_temp.chk('T4.2 the WFO_ADMIN-only employee is visible too',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = wfo_only_auth::text));
  perform pg_temp.chk('T4.3 every returned row belongs to THIS organization only',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'organization_id')::bigint <> ob));
  perform pg_temp.chk('T4.4 the platform System Administrator (a different organization''s employee) does not appear',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = v_platform::text));

  -- ══════════════════════════════════════════════════════════════════════════
  -- TEST 5: ownership -- one row, still owned by the tenant, in both views
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.chk('T5.0 exactly one wfo.wfo_employee row exists for Shiva-equivalent',
    (select count(*) from wfo.wfo_employee where auth_user_id = org_admin_auth) = 1);
  perform pg_temp.chk('T5.1 that one row''s organization_id is still Directory WFO Test Co',
    (select organization_id from wfo.wfo_employee where auth_user_id = org_admin_auth) = ob);

  -- ══════════════════════════════════════════════════════════════════════════
  -- TEST 6: isolation -- the tenant administrator has no way to widen scope (no parameter exists)
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.chk('T6.0 fn_employee_directory takes zero arguments (nothing to craft)',
    (select pronargs from pg_proc where oid = to_regprocedure('wfo.fn_employee_directory()')) = 0);

  -- ══════════════════════════════════════════════════════════════════════════
  -- TEST 7: an ORDINARY provider employee -- holds WFO_HR_EMPLOYEE READ at the provider
  -- organization (a real, non-trivial WFO_ADMIN grant there), but is NOT a confirmed System
  -- Administrator -- must be denied root aggregation and fall through to the TENANT branch
  -- (their own, provider-local employees only), never the cross-tenant aggregation.
  -- ══════════════════════════════════════════════════════════════════════════
  declare
    ordinary_provider_auth uuid; ordinary_provider_emp uuid;
  begin
    ordinary_provider_auth := pg_temp.mkuser_for('zz-wfodir-provider-ordinary@guard.test', v_platform);
    ordinary_provider_emp := wfo.fn_create_employee_record(admin.fn_provider_organization_id(), ordinary_provider_auth, null,
      jsonb_build_object('first_name', 'Provider', 'last_name', 'Ordinary', 'work_email', 'zz-wfodir-provider-ordinary@guard.test',
        'title', 'People Operations', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));
    -- WFO_ADMIN at the provider org -- a real WFO_HR_EMPLOYEE READ grant, explicitly NOT ADMIN/ORG_ADMIN.
    insert into admin.user_role (user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by, assigned_by_auth_user_id)
    select null, ordinary_provider_auth, wfo_admin_role, admin.fn_provider_organization_id(), ai.application_id, ai.module_id, ai.interface_id, true, null, v_platform
    from admin.application_interface ai where ai.application_id = v_wfo and ai.status = true and ai.interface_code = 'WFO_HR_EMPLOYEE';

    perform pg_temp.set_context(ordinary_provider_auth, admin.fn_provider_organization_id(), v_wfo);
    declare res2 record;
    begin
      select * into res2 from pg_temp.run(ordinary_provider_auth, 'select jsonb_agg(to_jsonb(t)) from wfo.fn_employee_directory() t');
      perform pg_temp.chk('T7.0 the call succeeds for the ordinary provider employee', res2.err is null, coalesce(res2.err, ''));
      perform pg_temp.chk('T7.1 they do NOT see Shiva-equivalent (root aggregation denied without confirmed-administrator status)',
        not exists (select 1 from jsonb_array_elements(coalesce(res2.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = org_admin_auth::text));
      perform pg_temp.chk('T7.2 they see only the provider organization''s own employees (the tenant branch, not the aggregation)',
        not exists (select 1 from jsonb_array_elements(coalesce(res2.result, '[]'::jsonb)) e where (e ->> 'organization_id')::bigint <> admin.fn_provider_organization_id()));
      perform pg_temp.chk('T7.3 they see themselves (an ordinary employee, in the TENANT branch which is not role-filtered)',
        exists (select 1 from jsonb_array_elements(coalesce(res2.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = ordinary_provider_auth::text));
    end;
  end;

  -- ══════════════════════════════════════════════════════════════════════════
  -- TEST 8: an INACTIVE ORG_ADMIN grant does not qualify -- deactivate Shiva-equivalent's grant
  -- entirely, confirm exclusion, then restore (this fixture's data is disposable, unlike Shiva's).
  -- ══════════════════════════════════════════════════════════════════════════
  update admin.user_role set status = false where auth_user_id = org_admin_auth and organization_id = ob and role_id = org_admin_role;
  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_wfo);
  select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from wfo.fn_employee_directory() t');
  perform pg_temp.chk('T8.0 the call still succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('T8.1 an INACTIVE ORG_ADMIN grant does not qualify the employee',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = org_admin_auth::text));
  update admin.user_role set status = true where auth_user_id = org_admin_auth and organization_id = ob and role_id = org_admin_role;

  -- ══════════════════════════════════════════════════════════════════════════
  -- TEST 9: an ORGANIZATION-OWNED custom role reusing the 'ORG_ADMIN' code string (a bespoke,
  -- tenant-scoped role, NOT the global seeded template -- role.organization_id IS NOT NULL) must
  -- not qualify an employee who holds only that.
  -- ══════════════════════════════════════════════════════════════════════════
  declare
    fake_org_admin_role bigint; custom_role_auth uuid; custom_role_emp uuid;
  begin
    insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
    values ('ORG_ADMIN', 'Look-alike role, organization-owned', 'Deliberately reuses the ORG_ADMIN code string to prove the global-template filter.', ob, v_root, true)
    returning role_id into fake_org_admin_role;

    custom_role_auth := pg_temp.mkuser_for('zz-wfodir-lookalike@guard.test', v_platform);
    custom_role_emp := wfo.fn_create_employee_record(ob, custom_role_auth, null,
      jsonb_build_object('first_name', 'Lookalike', 'last_name', 'RoleHolder', 'work_email', 'zz-wfodir-lookalike@guard.test',
        'title', 'Not Actually An Admin', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));
    insert into admin.user_role (user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by, assigned_by_auth_user_id)
    select null, custom_role_auth, fake_org_admin_role, ob, ai.application_id, ai.module_id, ai.interface_id, true, null, v_platform
    from admin.application_interface ai where ai.application_id = v_root and ai.status = true limit 1;

    perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_wfo);
    select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from wfo.fn_employee_directory() t');
    perform pg_temp.chk('T9.0 the call still succeeds', res.err is null, coalesce(res.err, ''));
    perform pg_temp.chk('T9.1 an organization-owned role reusing the ORG_ADMIN code does NOT qualify',
      not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'auth_user_id') = custom_role_auth::text));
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
  raise notice 'wfo_employee_directory_root_aggregation_352000_test: % / % passed', v_passed, v_total;
  raise notice '==================================================================';
  if v_failed > 0 then
    for r in select * from _t where not passed order by name loop
      raise notice 'FAILED: % -- %', r.name, r.detail;
    end loop;
  end if;
end $$;

rollback;
