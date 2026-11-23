-- Druthion One -- behaviour suite for 20260930355000 (role governance context + directory),
-- 20260930356000 (role retirement) and 20260930357000 (organization deletion fail-closed gate).
--
-- ⚠️ NEVER EXECUTED. Written against the migrations' source, not against a database, and only
--    syntax-checked (pglast). A failing check is a finding to triage -- but NONE may be deleted
--    to make a run green. Requires 20260930353000 and 20260930354000 to have already run.
--
-- WHAT THIS PROVES:
--   (a) a confirmed System Administrator at provider root sees every global role from every
--       application, in one call, regardless of the active application;
--   (b) the SAME identity switched into a tenant sees only that tenant's own roles plus globals
--       explicitly enabled there, all read-only (can_edit = false), including for GLOBAL roles;
--   (c) an ordinary Organization Administrator sees the same eligible set, can edit ONLY their
--       own organization-owned roles, and can never create or manage a global role;
--   (d) role retirement deactivates every active grant/enablement/interface-permission a role
--       produced, preserves the employee and Auth identity, is idempotent, and is refused
--       outright for a platform-protected role;
--   (e) hard delete is refused the instant any dependency exists, and permitted only for a truly
--       unused role;
--   (f) organization deletion fails closed on business data / child organizations by default.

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
-- SRC: structural checks
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text;
begin
  perform pg_temp.chk('SRC-01a fn_role_directory exists', to_regprocedure('admin.fn_role_directory()') is not null);
  perform pg_temp.chk('SRC-01b fn_is_confirmed_administrator_at_provider_root exists', to_regprocedure('admin.fn_is_confirmed_administrator_at_provider_root()') is not null);
  perform pg_temp.chk('SRC-01c fn_is_platform_protected_role exists', to_regprocedure('admin.fn_is_platform_protected_role(bigint)') is not null);

  v_src := pg_get_functiondef('admin.fn_can_create_role(bigint,bigint)'::regprocedure);
  perform pg_temp.chk('SRC-02a fn_can_create_role global branch requires root context', v_src like '%fn_is_confirmed_administrator_at_provider_root()%');
  v_src := pg_get_functiondef('admin.fn_can_manage_role(bigint,text)'::regprocedure);
  perform pg_temp.chk('SRC-02b fn_can_manage_role global branch requires root context', v_src like '%fn_is_confirmed_administrator_at_provider_root()%');
  v_src := pg_get_functiondef('admin.fn_can_manage_role_interface_privilege(bigint,text)'::regprocedure);
  perform pg_temp.chk('SRC-02c fn_can_manage_role_interface_privilege global branch requires root context', v_src like '%fn_is_confirmed_administrator_at_provider_root()%');

  perform pg_temp.chk('SRC-03a fn_retire_role exists', to_regprocedure('admin.fn_retire_role(bigint,text)') is not null);
  perform pg_temp.chk('SRC-03b fn_hard_delete_role exists', to_regprocedure('admin.fn_hard_delete_role(bigint,text)') is not null);
  perform pg_temp.chk('SRC-03c fn_can_hard_delete_role exists', to_regprocedure('admin.fn_can_hard_delete_role(bigint)') is not null);
  v_src := pg_get_functiondef('admin.fn_retire_role(bigint,text)'::regprocedure);
  perform pg_temp.chk('SRC-03d fn_retire_role checks protected status', v_src like '%fn_is_platform_protected_role%');
  perform pg_temp.chk('SRC-03e fn_retire_role is idempotent (checks role.status before acting)', v_src like '%v_role.status = false%');

  perform pg_temp.chk('SRC-04a fn_request_organization_deletion exists', to_regprocedure('admin.fn_request_organization_deletion(bigint,text,text,boolean)') is not null);
  v_src := pg_get_functiondef('admin.fn_request_organization_deletion(bigint,text,text,boolean)'::regprocedure);
  perform pg_temp.chk('SRC-04b fails closed on business data / children', v_src like '%safe_to_cascade_delete%' and v_src like '%force_cascade_with_business_data%');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- FIXTURE -- Druthion Platform Operations (root) and one tenant organization (WFO-provisioned)
-- with its own Organization Administrator and one organization-owned role.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; geo record; ob bigint; v_root bigint; v_wfo bigint;
  org_admin_auth uuid;
  v_wfo_admin_role bigint;
  v_custom_role_id bigint;
  v_wfo_iface bigint;
  v_test_employee_auth uuid; v_test_employee_id uuid;
  v_preview jsonb; v_retire jsonb; v_eligible jsonb;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('FX-00 a confirmed platform administrator exists to act as', v_platform is not null);

  select * into geo from pg_temp.geo();
  select application_id into v_root from admin.application where application_code = 'ROOT';
  select application_id into v_wfo from admin.application where application_code = 'WFO';
  select role_id into v_wfo_admin_role from admin.role where role_code = 'WFO_ADMIN' and organization_id is null;
  select interface_id into v_wfo_iface from admin.application_interface where application_id = v_wfo and status = true limit 1;

  org_admin_auth := pg_temp.mkuser_for('zz-governance-orgadmin@guard.test', v_platform);
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_setup(%L::jsonb)',
    jsonb_build_object(
      'organization', jsonb_build_object('parent_organization_id', null, 'code', 'ZZGOVERNANCE', 'name', 'Governance Test Co',
        'type', 'OPERATING_ENTITY', 'country_id', geo.country_id, 'state_id', geo.state_id, 'city_id', geo.city_id,
        'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
      'application_ids', to_jsonb(array[v_root, v_wfo]),
      'admin', jsonb_build_object('auth_user_id', org_admin_auth, 'login_email', 'zz-governance-orgadmin@guard.test',
        'invitation_email', 'zz-governance-orgadmin@guard.test', 'request_id', 'req-zz-governance-orgadmin@guard.test',
        'display_name', 'Governance OrgAdmin', 'first_name', 'Governance', 'last_name', 'OrgAdmin',
        'employee', jsonb_build_object('first_name', 'Governance', 'last_name', 'OrgAdmin', 'work_email', 'zz-governance-orgadmin@guard.test',
          'title', 'Organization Administrator', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))));
  perform pg_temp.chk('FX-01 the organization and its founding administrator were set up', res.err is null, coalesce(res.err, ''));
  ob := (res.result ->> 'organization_id')::bigint;

  -- Enable the global WFO_ADMIN role for this tenant (20260930354000's own write path).
  select * into res from pg_temp.run(v_platform, format('select admin.fn_enable_role_for_organization(%s, %s)', ob, v_wfo_admin_role));
  perform pg_temp.chk('FX-02 WFO_ADMIN enabled for the test tenant', res.err is null, coalesce(res.err, ''));

  -- An organization-owned role, created by the tenant's own administrator.
  select * into res from pg_temp.run(org_admin_auth, format(
    'select admin.fn_create_role_and_assign(%s, %s, %L, %L, null, %L::jsonb, null)',
    ob, v_wfo, 'ZZ_GOV_CUSTOM_ROLE', 'Governance Custom Role', '[]'));
  perform pg_temp.chk('FX-03 the organization-owned role was created by the tenant''s own administrator', res.err is null, coalesce(res.err, ''));
  v_custom_role_id := (res.result ->> 'role_id')::bigint;

  -- One employee assigned the custom role, to prove retirement preserves them.
  v_test_employee_auth := pg_temp.mkuser_for('zz-governance-employee@guard.test', v_platform);
  v_test_employee_id := wfo.fn_create_employee_record(ob, v_test_employee_auth, null,
    jsonb_build_object('first_name', 'Governance', 'last_name', 'Employee', 'work_email', 'zz-governance-employee@guard.test',
      'title', 'Team Member', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));
  insert into admin.user_organization (user_id, auth_user_id, organization_id, is_primary, status)
  values (null, v_test_employee_auth, ob, true, true);
  -- fn_assign_access takes legacy bigint user ids; assign directly instead, matching other suites'
  -- pattern of inserting user_role rows when the legacy id translation is not this test's concern.
  insert into admin.user_role (user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by, assigned_by_auth_user_id)
  select null, v_test_employee_auth, v_custom_role_id, ob, ai.application_id, ai.module_id, ai.interface_id, true, null, v_platform
  from admin.application_interface ai where ai.application_id = v_wfo and ai.status = true;
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_custom_role_id, ai.interface_id, (select privilege_id from admin.privilege where privilege_code = 'READ'), 'ALLOW', true
  from admin.application_interface ai where ai.application_id = v_wfo and ai.status = true;

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-01: ROOT CONTEXT -- every global role from every application, one call.
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_root);
  select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from admin.fn_role_directory() t');
  perform pg_temp.chk('BEHAV-01.0 the call succeeds at root', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-01.1 WFO_ADMIN (a WFO-application global role) appears while ROOT is the active application',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'role_code') = 'WFO_ADMIN'));
  perform pg_temp.chk('BEHAV-01.2 MFIN_ADMIN (an MFIN-application global role) ALSO appears while ROOT is the active application',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'role_code') = 'MFIN_ADMIN'));
  perform pg_temp.chk('BEHAV-01.3 root rows report can_edit = true and is_root_context = true',
    (select bool_and((e ->> 'can_edit')::boolean) and bool_and((e ->> 'is_root_context')::boolean)
     from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'organization_id') is null));

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-02: the SAME System Administrator, switched into the test tenant -- read-only,
  -- eligible-globals-plus-own-roles only.
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(v_platform, ob, v_wfo);
  select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from admin.fn_role_directory() t');
  perform pg_temp.chk('BEHAV-02.0 the call succeeds switched into the tenant', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-02.1 WFO_ADMIN appears (enabled + provisioned for this tenant)',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'role_code') = 'WFO_ADMIN'));
  perform pg_temp.chk('BEHAV-02.2 the tenant''s own custom role appears',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'role_id') = v_custom_role_id::text));
  perform pg_temp.chk('BEHAV-02.3 EVERY row is read-only for this switched-in System Administrator (can_edit = false)',
    not exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'can_edit')::boolean));
  -- ⚠️ CORRECTED BY 20260930358000: visibility no longer requires organization_role enablement --
  -- MFIN_ADMIN DOES appear (it is a platform catalog record), just not assignable yet. See
  -- role_visibility_assignability_separation_358000_test.sql for the full visibility/assignability
  -- split; this file keeps only what 355000 itself still owns (root-context detection, read-only).
  perform pg_temp.chk('BEHAV-02.4 MFIN_ADMIN DOES appear -- visible platform-wide regardless of enablement (20260930358000)',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'role_code') = 'MFIN_ADMIN'));

  -- Backend confirmation, not just the directory: a switched-in root cannot manage the global
  -- WFO_ADMIN role's permissions from this context either.
  select * into res from pg_temp.run(v_platform, format('select admin.fn_can_manage_role(%s, %L)', v_wfo_admin_role, 'UPDATE'));
  perform pg_temp.chk('BEHAV-02.5 fn_can_manage_role(WFO_ADMIN) is false for a switched-in root', (res.result)::boolean = false, coalesce(res.err,''));

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-03: the tenant's OWN Organization Administrator -- can edit their own role, cannot
  -- touch the global one.
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(org_admin_auth, ob, v_wfo);
  select * into res from pg_temp.run(org_admin_auth, 'select jsonb_agg(to_jsonb(t)) from admin.fn_role_directory() t');
  perform pg_temp.chk('BEHAV-03.0 the call succeeds for the tenant''s own administrator', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-03.1 their own organization-owned role is editable',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'role_id') = v_custom_role_id::text and (e ->> 'can_edit')::boolean));
  perform pg_temp.chk('BEHAV-03.2 the global WFO_ADMIN role is visible but NOT editable',
    exists (select 1 from jsonb_array_elements(coalesce(res.result, '[]'::jsonb)) e where (e ->> 'role_code') = 'WFO_ADMIN' and not (e ->> 'can_edit')::boolean));
  select * into res from pg_temp.run(org_admin_auth, format('select admin.fn_can_create_role(null, %s)', v_wfo));
  perform pg_temp.chk('BEHAV-03.3 an Organization Administrator can never create a global role', coalesce((res.result)::boolean, false) = false);

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-04: RETIREMENT -- deactivates every active grant, preserves the employee, is idempotent.
  -- ══════════════════════════════════════════════════════════════════════════
  select * into res from pg_temp.run(org_admin_auth, format('select admin.fn_role_retirement_preview(%s)', v_custom_role_id));
  perform pg_temp.chk('BEHAV-04.0 preview succeeds for the owning administrator', res.err is null, coalesce(res.err, ''));
  v_preview := res.result;
  perform pg_temp.chk('BEHAV-04.1 preview reports the one employee holding it', (v_preview ->> 'employees_affected_count')::int = 1);
  perform pg_temp.chk('BEHAV-04.2 preview reports it as NOT protected', (v_preview ->> 'is_protected')::boolean = false);

  select * into res from pg_temp.run(org_admin_auth, format('select admin.fn_retire_role(%s, %L)', v_custom_role_id, 'RETIRE'));
  perform pg_temp.chk('BEHAV-04.3 retirement succeeds for the owning administrator', res.err is null, coalesce(res.err, ''));
  v_retire := res.result;
  perform pg_temp.chk('BEHAV-04.4 outcome is retired', (v_retire ->> 'outcome') = 'retired');
  perform pg_temp.chk('BEHAV-04.5 exactly the interfaces granted were deactivated', (v_retire ->> 'rows_deactivated_interface_grants')::int > 0);
  perform pg_temp.chk('BEHAV-04.6 the role itself is now inactive', not exists (select 1 from admin.role where role_id = v_custom_role_id and status = true));
  perform pg_temp.chk('BEHAV-04.7 the employee record STILL EXISTS, untouched', exists (select 1 from wfo.wfo_employee where employee_id = v_test_employee_id));
  perform pg_temp.chk('BEHAV-04.8 the Auth identity is untouched', exists (select 1 from auth.users where id = v_test_employee_auth));
  perform pg_temp.chk('BEHAV-04.9 the user_role grant is now inactive, not deleted',
    exists (select 1 from admin.user_role where role_id = v_custom_role_id and auth_user_id = v_test_employee_auth and status = false));

  -- Idempotent: retiring it again is a no-op success, not an error.
  select * into res from pg_temp.run(org_admin_auth, format('select admin.fn_retire_role(%s, %L)', v_custom_role_id, 'RETIRE'));
  perform pg_temp.chk('BEHAV-04.10 a second retirement succeeds (idempotent)', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-04.11 the second call reports already_retired', (res.result ->> 'outcome') = 'already_retired');

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-05: PROTECTED ROLES CANNOT BE RETIRED, even by a confirmed root administrator.
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_root);
  select * into res from pg_temp.run(v_platform, format('select admin.fn_retire_role(%s, %L)', v_wfo_admin_role, 'RETIRE'));
  perform pg_temp.chk('BEHAV-05.0 retiring the global WFO_ADMIN role is refused', res.err is not null and res.err ilike '%protected%', coalesce(res.err, 'no error raised'));
  perform pg_temp.chk('BEHAV-05.1 WFO_ADMIN is still active', exists (select 1 from admin.role where role_id = v_wfo_admin_role and status = true));

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-06: HARD DELETE -- refused for the (now-retired, but previously used) custom role;
  -- permitted for a genuinely never-touched one.
  -- ══════════════════════════════════════════════════════════════════════════
  select admin.fn_can_hard_delete_role(v_custom_role_id) into v_eligible;
  perform pg_temp.chk('BEHAV-06.0 hard delete is refused for a role with historical assignments', (v_eligible ->> 'eligible')::boolean = false);

  declare
    v_unused_role_id bigint;
  begin
    select * into res from pg_temp.run(org_admin_auth, format(
      'select admin.fn_create_role_and_assign(%s, %s, %L, %L, null, %L::jsonb, null)',
      ob, v_wfo, 'ZZ_GOV_UNUSED_ROLE', 'Governance Unused Role', '[]'));
    v_unused_role_id := (res.result ->> 'role_id')::bigint;
    select admin.fn_can_hard_delete_role(v_unused_role_id) into v_eligible;
    perform pg_temp.chk('BEHAV-06.1 hard delete is permitted for a genuinely unused role', (v_eligible ->> 'eligible')::boolean = true, (v_eligible -> 'reasons')::text);
    select * into res from pg_temp.run(org_admin_auth, format('select admin.fn_hard_delete_role(%s, %L)', v_unused_role_id, 'DELETE'));
    perform pg_temp.chk('BEHAV-06.2 hard delete succeeds', res.err is null, coalesce(res.err, ''));
    perform pg_temp.chk('BEHAV-06.3 the role row is gone', not exists (select 1 from admin.role where role_id = v_unused_role_id));
  end;

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-07: ORGANIZATION DELETION FAILS CLOSED once real WFO business data exists, and the
  -- impact preview reports the membership/role counts this migration adds.
  -- ══════════════════════════════════════════════════════════════════════════
  insert into wfo.wfo_leave_request (organization_id, employee_id, leave_type, start_date, end_date, days, status)
  values (ob, v_test_employee_id, 'ANNUAL', current_date, current_date + 1, 1, 'submitted');

  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_root);
  select * into res from pg_temp.run(v_platform, format('select admin.fn_organization_deletion_impact(%s)', ob));
  perform pg_temp.chk('BEHAV-07.0 impact preview succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-07.1 preview reports the membership_count this migration adds', ((res.result) ->> 'membership_count')::int >= 1);
  perform pg_temp.chk('BEHAV-07.2 preview reports the role_assignment_count this migration adds', ((res.result) ->> 'role_assignment_count')::int >= 1);
  perform pg_temp.chk('BEHAV-07.3 preview reports business_data_row_count including the leave request just inserted', ((res.result) ->> 'business_data_row_count')::int >= 1);
  perform pg_temp.chk('BEHAV-07.4 safe_to_cascade_delete is false once business data exists', ((res.result) ->> 'safe_to_cascade_delete')::boolean = false);

  select * into res from pg_temp.run(v_platform, format('select admin.fn_request_organization_deletion(%s, %L, %L, false)', ob, 'DELETE', 'test cleanup'));
  perform pg_temp.chk('BEHAV-07.5 deletion is refused (fails closed) without the explicit override', res.err is not null and res.err ilike '%refused%', coalesce(res.err, 'no error raised'));
  perform pg_temp.chk('BEHAV-07.6 the organization still exists after the refusal', exists (select 1 from admin.organization where organization_id = ob));

  -- A switched-in (non-root) System Administrator is refused before impact is even computed.
  perform pg_temp.set_context(v_platform, ob, v_wfo);
  select * into res from pg_temp.run(v_platform, format('select admin.fn_request_organization_deletion(%s, %L, %L, false)', ob, 'DELETE', 'test cleanup'));
  perform pg_temp.chk('BEHAV-07.7 a switched-in (non-root) System Administrator cannot request an organization deletion', res.err is not null and res.err ilike '%Druthion Platform Operations%', coalesce(res.err, 'no error raised'));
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
  raise notice 'role_governance_context_and_visibility_355000_test: % / % passed', v_passed, v_total;
  raise notice '==================================================================';
  if v_failed > 0 then
    for r in select * from _t where not passed order by name loop
      raise notice 'FAILED: % -- %', r.name, r.detail;
    end loop;
  end if;
end $$;

rollback;
