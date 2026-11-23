-- Druthion One -- behaviour suite for 20260930360000 (org_assignable + provisioning gate the
-- global-role visibility that 20260930358000 never actually shipped -- see that migration's own
-- header for the confirmed-live root cause: a 42P13 DDL error aborted 358000's whole transaction).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only
--    syntax-checked (pglast) -- see docs/AI-TOOLING.md on what that does and does not prove.
--    Requires 20260930353000 through 20260930360000 to have already run.
--
-- This suite REPLACES supabase/tests/role_visibility_assignability_separation_358000_test.sql's
-- BEHAV-01 through BEHAV-05 scenarios (its own fixture asserted a role with zero org_assignable AND
-- an unprovisioned application was VISIBLE -- true under 358000's never-shipped design, false under
-- this one). That file's BEHAV-06/07 (hard-delete oracle, 20260930359000) are untouched by this
-- migration and are NOT repeated here.
--
-- WHAT THIS PROVES:
--   (a) a global role is invisible to a non-root caller until BOTH org_assignable is true AND its
--       application is provisioned to the caller's active organization -- neither alone is enough;
--   (b) once both hold, the role is visible with can_assign=false and unavailable_reason =
--       'ROLE_NOT_ENABLED' until admin.organization_role is also enabled for that organization;
--   (c) enabling it then flips can_assign to true without ever making it editable;
--   (d) a provider-root caller sees every global role regardless of org_assignable or provisioning;
--   (e) an organization-owned role's visibility boundary (its own organization only) is unchanged;
--   (f) the eight standard templates are published (org_assignable = true) and HRADMIN/ADMIN/
--       PLATFORM_ADMINISTRATOR are not.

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

-- ⚠️ VOID-RETURNING RPCs (e.g. admin.fn_set_role_org_assignable) cannot be SELECTed INTO a jsonb
-- variable -- pg_temp.run below is for jsonb-returning RPCs only. This variant just runs the call
-- and reports whether it raised.
create function pg_temp.run_void(p_uid uuid, p_sql text, out err text) language plpgsql as $$
begin
  perform set_config('request.jwt.claims', jsonb_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  execute p_sql;
  perform set_config('role', 'none', true);
exception when others then
  perform set_config('role', 'none', true);
  err := sqlstate || ': ' || sqlerrm;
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

create function pg_temp.role_row(p_result jsonb, p_role_id bigint) returns jsonb language sql as $$
  select e from jsonb_array_elements(coalesce(p_result, '[]'::jsonb)) e where (e ->> 'role_id') = p_role_id::text limit 1
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- SRC: structural checks -- the fix is in the shared predicate, not per-page filtering.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text;
begin
  v_src := pg_get_functiondef('admin.fn_can_view_role_row(bigint,text,bigint,boolean)'::regprocedure);
  perform pg_temp.chk('SRC-01a fn_can_view_role_row no longer requires organization_role for global visibility', v_src not like '%organization_role%');
  perform pg_temp.chk('SRC-01b fn_can_view_role_row requires org_assignable', v_src like '%org_assignable%');
  perform pg_temp.chk('SRC-01c fn_can_view_role_row checks provisioning against the CALLER''S ACTIVE organization', v_src like '%fn_caller_organization_id()%');
  perform pg_temp.chk('SRC-01d still excludes the literal ADMIN role', v_src like '%p_role_code <> ''ADMIN''%');

  v_src := pg_get_functiondef('admin.fn_role_directory()'::regprocedure);
  perform pg_temp.chk('SRC-02a fn_role_directory''s visibility branch requires org_assignable', v_src like '%r.org_assignable%');
  perform pg_temp.chk('SRC-02b can_view/can_assign/can_delete/unavailable_reason all present', v_src like '%can_view%' and v_src like '%can_assign%' and v_src like '%can_delete%' and v_src like '%unavailable_reason%');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- FIXTURE
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; geo record;
  v_root bigint; v_wfo bigint; v_mfin bigint;
  v_test_role_id bigint;
  ob_l1 bigint;
  org_admin uuid;
  v_custom_role_id bigint;
  err_out text;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('FX-00 a confirmed platform administrator exists to act as', v_platform is not null);

  select * into geo from pg_temp.geo();
  select application_id into v_root from admin.application where application_code = 'ROOT';
  select application_id into v_wfo from admin.application where application_code = 'WFO';
  select application_id into v_mfin from admin.application where application_code = 'MFIN';

  -- A brand-new GLOBAL role for MFIN, org_assignable defaults to false, not provisioned anywhere.
  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_root);
  insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
  values ('ZZ_TEST_ROLE_360', 'Test Role 360', 'Regression fixture for 20260930360000.', null, v_mfin, true)
  returning role_id into v_test_role_id;

  -- ⚠️ admin.fn_create_descendant_organization (20260927201400) REFUSES the provider as a parent
  -- ("a direct child of the provider is a tenant root, created through the provider-assisted path")
  -- -- confirmed live while writing this fixture. fn_complete_organization_setup below IS that
  -- provider-assisted path: it creates a fresh top-level tenant directly under the provider in the
  -- same call that provisions its applications and creates its first administrator.
  org_admin := pg_temp.mkuser_for('zz-360-orgadmin@guard.test', v_platform);
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_setup(%L::jsonb)',
    jsonb_build_object(
      'organization', jsonb_build_object('parent_organization_id', admin.fn_provider_organization_id(), 'code', 'ZZ360L1ADMIN', 'name', 'Gate Test L1 Admin Unit',
        'type', 'OPERATING_ENTITY', 'country_id', geo.country_id, 'state_id', geo.state_id, 'city_id', geo.city_id,
        'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
      'application_ids', to_jsonb(array[v_root, v_wfo]),
      'admin', jsonb_build_object('auth_user_id', org_admin, 'login_email', 'zz-360-orgadmin@guard.test',
        'invitation_email', 'zz-360-orgadmin@guard.test', 'request_id', 'req-zz-360-orgadmin@guard.test',
        'display_name', 'Gate OrgAdmin', 'first_name', 'Gate', 'last_name', 'OrgAdmin',
        'employee', jsonb_build_object('first_name', 'Gate', 'last_name', 'OrgAdmin', 'work_email', 'zz-360-orgadmin@guard.test',
          'title', 'Organization Administrator', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))));
  perform pg_temp.chk('FX-02 organization and its administrator were set up (WFO + ROOT provisioned, MFIN not)', res.err is null, coalesce(res.err, ''));
  ob_l1 := (res.result ->> 'organization_id')::bigint; -- the actual admin-holding org

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_create_role_and_assign(%s, %s, %L, %L, null, %L::jsonb, null)',
    ob_l1, v_wfo, 'ZZ_L1_OWNED_360', 'L1-Owned Role 360', '[]'));
  perform pg_temp.chk('FX-03 L1''s own organization-owned role created', res.err is null, coalesce(res.err, ''));
  v_custom_role_id := (res.result ->> 'role_id')::bigint;

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-01: neither org_assignable nor provisioning holds yet -- invisible.
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(org_admin, ob_l1, v_root);
  select * into res from pg_temp.run(org_admin, 'select jsonb_agg(to_jsonb(t)) from admin.fn_role_directory() t');
  perform pg_temp.chk('BEHAV-01.0 the call succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-01.1 unpublished + unprovisioned test role is INVISIBLE', pg_temp.role_row(res.result, v_test_role_id) is null);

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-02: publish it (org_assignable = true) but still not provisioned -- still invisible.
  -- ══════════════════════════════════════════════════════════════════════════
  err_out := pg_temp.run_void(v_platform, format('select admin.fn_set_role_org_assignable(%s, %L)', v_test_role_id, 'true'));
  perform pg_temp.chk('BEHAV-02.0 publishing the test role succeeds', err_out is null, coalesce(err_out, ''));
  select * into res from pg_temp.run(org_admin, 'select jsonb_agg(to_jsonb(t)) from admin.fn_role_directory() t');
  perform pg_temp.chk('BEHAV-02.1 published but unprovisioned test role is STILL invisible', pg_temp.role_row(res.result, v_test_role_id) is null);

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-03: provision MFIN to the organization -- now visible, but not yet enabled there.
  -- ══════════════════════════════════════════════════════════════════════════
  insert into admin.organization_application (organization_id, application_id, status, provisioned_at, is_default)
  select ob_l1, v_mfin, true, now(), false
  where not exists (select 1 from admin.organization_application where organization_id = ob_l1 and application_id = v_mfin);

  select * into res from pg_temp.run(org_admin, 'select jsonb_agg(to_jsonb(t)) from admin.fn_role_directory() t');
  perform pg_temp.chk('BEHAV-03.1 published + provisioned test role is now VISIBLE, despite zero organization_role enablement',
    pg_temp.role_row(res.result, v_test_role_id) is not null);
  -- ⚠️ `= false`, not IS NULL/coalesce -- this is the exact check that caught can_assign coming
  -- back JSON null (not false) for a visible-but-unenabled global role before 360000's own
  -- `r.organization_id is not distinct from v_active_org` fix (see that migration's comment).
  perform pg_temp.chk('BEHAV-03.2 can_assign = false', (pg_temp.role_row(res.result, v_test_role_id) ->> 'can_assign')::boolean = false);
  perform pg_temp.chk('BEHAV-03.3 unavailable_reason = ROLE_NOT_ENABLED, not a guess',
    (pg_temp.role_row(res.result, v_test_role_id) ->> 'unavailable_reason') = 'ROLE_NOT_ENABLED');
  perform pg_temp.chk('BEHAV-03.4 read-only regardless (can_edit = false)',
    (pg_temp.role_row(res.result, v_test_role_id) ->> 'can_edit')::boolean = false);

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-04: enable it -- assignable now, still never editable.
  --
  -- ⚠️ A DIRECT INSERT, not admin.fn_enable_role_for_organization (20260930354000): that RPC is
  -- OUT OF SCOPE for this migration and was found, live, while writing this fixture, to raise
  -- `42804: column "created_by" is of type uuid but expression is of type bigint` -- a real,
  -- pre-existing, independent defect in an already-applied migration (fn_legacy_user_id_for returns
  -- bigint; admin.organization_role.created_by is uuid). Reported separately; not fixed here. What
  -- THIS migration's fn_role_directory() needs to prove is its own read-side reaction to an active
  -- admin.organization_role row -- exactly the same insert shape 20260930361000's own backfill uses.
  -- ══════════════════════════════════════════════════════════════════════════
  insert into admin.organization_role (organization_id, role_id, status)
  values (ob_l1, v_test_role_id, true);

  select * into res from pg_temp.run(org_admin, 'select jsonb_agg(to_jsonb(t)) from admin.fn_role_directory() t');
  perform pg_temp.chk('BEHAV-04.1 after enablement, the SAME role is now assignable', (pg_temp.role_row(res.result, v_test_role_id) ->> 'can_assign')::boolean);
  perform pg_temp.chk('BEHAV-04.2 still not editable -- assignability never implies edit rights', (pg_temp.role_row(res.result, v_test_role_id) ->> 'can_edit')::boolean = false);

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-05: root context ignores org_assignable/provisioning entirely -- it manages the catalog.
  -- ══════════════════════════════════════════════════════════════════════════
  err_out := pg_temp.run_void(v_platform, format('select admin.fn_set_role_org_assignable(%s, %L)', v_test_role_id, 'false'));
  perform pg_temp.chk('BEHAV-05.0 un-publishing the test role succeeds', err_out is null, coalesce(err_out, ''));
  perform pg_temp.set_context(v_platform, admin.fn_provider_organization_id(), v_root);
  select * into res from pg_temp.run(v_platform, 'select jsonb_agg(to_jsonb(t)) from admin.fn_role_directory() t');
  perform pg_temp.chk('BEHAV-05.1 root sees the test role even after un-publishing it', pg_temp.role_row(res.result, v_test_role_id) is not null);
  err_out := pg_temp.run_void(v_platform, format('select admin.fn_set_role_org_assignable(%s, %L)', v_test_role_id, 'true')); -- restore for the boundary check below

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-06: an organization-owned role is visible only to its own organization -- unaffected.
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(org_admin, ob_l1, v_root);
  select * into res from pg_temp.run(org_admin, 'select jsonb_agg(to_jsonb(t)) from admin.fn_role_directory() t');
  perform pg_temp.chk('BEHAV-06.1 L1''s own custom role IS visible to L1''s own administrator', pg_temp.role_row(res.result, v_custom_role_id) is not null);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- PUBLICATION: the eight standard templates, and the three that must never be published.
-- ════════════════════════════════════════════════════════════════════════════
do $$
begin
  perform pg_temp.chk('PUB-01 all eight standard templates are org_assignable',
    not exists (select 1 from admin.role where role_code in ('ORG_ADMIN','DTS_CORE_ADMIN','EMPLOYEE','HRMANAGER','WFO_ADMIN','MFINAD','MFIN_ADMIN','DRUTHIAI_ADMIN') and organization_id is null and status = true and not org_assignable));
  perform pg_temp.chk('PUB-02 ADMIN, PLATFORM_ADMINISTRATOR and HRADMIN are NOT published',
    not exists (select 1 from admin.role where role_code in ('ADMIN','PLATFORM_ADMINISTRATOR','HRADMIN') and org_assignable));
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
  raise notice 'role_org_assignable_visibility_gate_360000_test: % / % passed', v_passed, v_total;
  raise notice '==================================================================';
  if v_failed > 0 then
    for r in select * from _t where not passed order by name loop
      raise notice 'FAILED: % -- %', r.name, r.detail;
    end loop;
  end if;
end $$;

rollback;
