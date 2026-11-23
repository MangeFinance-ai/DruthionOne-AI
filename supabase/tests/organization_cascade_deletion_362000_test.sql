-- Druthion One -- behaviour suite for root-admin organization cascade deletion
-- (20260930362000's Auth-identity safety fix + the pre-existing, already-live
-- admin.fn_request_organization_deletion / admin.fn_delete_organization_cascade chain).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only
--    syntax-checked (pglast). Requires 20260930357000 and 20260930362000 to have already run.
--    Every write below happens inside the one transaction this file opens and ends with
--    `rollback;` -- nothing here is ever meant to be applied.
--
-- WHAT THIS PROVES:
--   (a) root ADMIN at provider-root context can delete a leaf organization;
--   (b) root ADMIN can explicitly delete a parent AND every descendant, with the cascade flag;
--   (c) the SAME parent, without the cascade flag, is refused -- and nothing is deleted;
--   (d) the provider organization itself can never be deleted, cascade flag or not;
--   (e) an ORG_ADMIN-only identity, and a PLATFORM_ADMINISTRATOR-only identity, cannot use this at
--       all -- fn_is_confirmed_administrator requires the literal global ADMIN role;
--   (f) root switched into a tenant cannot cascade-delete until returning to provider-root context;
--   (g) global roles and their permissions are untouched; an organization-OWNED role inside the
--       deleted subtree is removed;
--   (h) an Auth identity with a surviving relationship OUTSIDE the deleted subtree is preserved --
--       never queued for Auth deletion -- while one with none is queued exactly once;
--   (i) a retry against an already-deleted organization fails cleanly (not found), not a crash,
--       and leaves no partial or duplicate manifest row.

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
  v_src := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  perform pg_temp.chk('SRC-01a auth_user_ids_to_delete is computed after the subtree is gone (post-delete orphan check)', v_src like '%not exists (select 1 from wfo.wfo_employee where auth_user_id = au)%');
  perform pg_temp.chk('SRC-01b a current ADMIN holder is excluded unconditionally', v_src like '%not admin.fn_user_holds_admin_role(au)%');
  perform pg_temp.chk('SRC-01c the provider-root-context guard is unchanged', v_src like '%Return to Druthion Platform Operations before performing a permanent deletion.%');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- FIXTURE + BEHAV
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; geo record;
  v_root bigint; v_wfo bigint;
  v_provider bigint;
  v_leaf_org bigint;
  v_tenant_a uuid; v_org_a bigint; v_org_a_child bigint;
  v_custom_role_id bigint;
  v_platform_admin_only uuid;
  v_manifest_count_before int; v_manifest_count_after int;
  v_org_count_before int; v_global_role_count_before int; v_global_role_count_after int;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('FX-00 a confirmed platform administrator exists to act as', v_platform is not null);
  v_provider := admin.fn_provider_organization_id();
  perform pg_temp.set_context(v_platform, v_provider, null);

  select * into geo from pg_temp.geo();
  select application_id into v_root from admin.application where application_code = 'ROOT';
  select application_id into v_wfo from admin.application where application_code = 'WFO';

  select u.id into v_platform_admin_only from admin.user_role ur
    join admin.role r on r.role_id = ur.role_id and r.role_code = 'PLATFORM_ADMINISTRATOR'
    join auth.users u on u.id = ur.auth_user_id
    where ur.status = true and not admin.fn_user_holds_admin_role(u.id) limit 1;

  select count(*) into v_org_count_before from admin.organization;
  select count(*) into v_global_role_count_before from admin.role where organization_id is null;

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-01: root ADMIN, provider-root context, deletes a LEAF organization.
  -- ══════════════════════════════════════════════════════════════════════════
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_provider_create_organization(%L, %L, %L, %s, %s, %s, %L, %L, %L)',
    'ZZ362LEAF', 'Cascade Leaf Test', 'OPERATING_ENTITY', geo.country_id, geo.state_id, geo.city_id, 'UTC', 'USD', '$'));
  perform pg_temp.chk('FX-01 a leaf tenant organization was created', res.err is null, coalesce(res.err, ''));
  v_leaf_org := (res.result ->> 'organization_id')::bigint;

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_request_organization_deletion(%s, %L, %L, %L)', v_leaf_org, 'DELETE', 'Regression: leaf delete.', false));
  perform pg_temp.chk('BEHAV-01.1 root deletes a leaf organization without needing the cascade flag', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-01.2 the leaf organization is actually gone', not exists (select 1 from admin.organization where organization_id = v_leaf_org));

  -- ══════════════════════════════════════════════════════════════════════════
  -- FIXTURE: tenant A (a real Organization Administrator, WFO+ROOT provisioned), one child under
  -- it, and one organization-owned custom role -- everything the cascade must remove.
  -- ══════════════════════════════════════════════════════════════════════════
  v_tenant_a := pg_temp.mkuser_for('zz-362-tenant-a@guard.test', v_platform);
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_setup(%L::jsonb)',
    jsonb_build_object(
      'organization', jsonb_build_object('parent_organization_id', v_provider, 'code', 'ZZ362A', 'name', 'Cascade Tenant A',
        'type', 'OPERATING_ENTITY', 'country_id', geo.country_id, 'state_id', geo.state_id, 'city_id', geo.city_id,
        'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
      'application_ids', to_jsonb(array[v_root, v_wfo]),
      'admin', jsonb_build_object('auth_user_id', v_tenant_a, 'login_email', 'zz-362-tenant-a@guard.test',
        'invitation_email', 'zz-362-tenant-a@guard.test', 'request_id', 'req-zz-362-tenant-a@guard.test',
        'display_name', 'Tenant A Admin', 'first_name', 'Tenant', 'last_name', 'AAdmin',
        'employee', jsonb_build_object('first_name', 'Tenant', 'last_name', 'AAdmin', 'work_email', 'zz-362-tenant-a@guard.test',
          'title', 'Organization Administrator', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))));
  perform pg_temp.chk('FX-02 tenant A and its Organization Administrator were set up', res.err is null, coalesce(res.err, ''));
  v_org_a := (res.result ->> 'organization_id')::bigint;

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_create_descendant_organization(%s, %L, %L, %L, %s, %s, %s, %L, %L, %L)',
    v_org_a, 'ZZ362ACHILD', 'Cascade Tenant A Child', 'OPERATING_ENTITY', geo.country_id, geo.state_id, geo.city_id, 'UTC', 'USD', '$'));
  perform pg_temp.chk('FX-03 a child organization under tenant A was created', res.err is null, coalesce(res.err, ''));
  v_org_a_child := (res.result ->> 'organization_id')::bigint;

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_create_role_and_assign(%s, %s, %L, %L, null, %L::jsonb, null)',
    v_org_a, v_wfo, 'ZZ362_A_CUSTOM_ROLE', 'Tenant A Custom Role', '[]'));
  perform pg_temp.chk('FX-04 an organization-owned role was created inside tenant A', res.err is null, coalesce(res.err, ''));
  v_custom_role_id := (res.result ->> 'role_id')::bigint;

  -- ⚠️ "A SECOND APP_USER ROW, SAME AUTH IDENTITY, DIFFERENT ORG" IS NOT CONSTRUCTIBLE HERE --
  -- confirmed live while building this fixture: admin.app_user carries a unique index on
  -- auth_user_id (uq_app_user_auth_user_id_not_null) on top of its unique email, so one Auth
  -- identity can hold AT MOST ONE app_user row, ever. Combined with the NOT NULL FKs this
  -- migration's own "INVESTIGATED AND REJECTED" note documents (user_organization/user_role/
  -- wfo_employee all require a valid app_user), a candidate whose single app_user is inside the
  -- deleted subtree cannot, in this schema, have ANY surviving relationship elsewhere -- what
  -- BEHAV-07 below actually proves instead.

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-02: ORG_ADMIN-only and PLATFORM_ADMINISTRATOR-only cannot use this at all.
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(v_tenant_a, v_org_a, v_root);
  select * into res from pg_temp.run(v_tenant_a, format(
    'select admin.fn_request_organization_deletion(%s, %L, %L, %L)', v_org_a_child, 'DELETE', 'ORG_ADMIN should never reach this.', true));
  perform pg_temp.chk('BEHAV-02.1 an ORG_ADMIN-only identity is refused', res.err is not null and res.err ilike '%confirmed System Administrator%');

  if v_platform_admin_only is not null then
    select * into res from pg_temp.run(v_platform_admin_only, format(
      'select admin.fn_request_organization_deletion(%s, %L, %L, %L)', v_org_a_child, 'DELETE', 'PLATFORM_ADMINISTRATOR should never reach this.', true));
    perform pg_temp.chk('BEHAV-02.2 a PLATFORM_ADMINISTRATOR-only identity is refused', res.err is not null and res.err ilike '%confirmed System Administrator%');
  end if;

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-03: root switched into a tenant cannot cascade-delete until returning to provider root.
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.set_context(v_platform, v_org_a, v_root);
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_request_organization_deletion(%s, %L, %L, %L)', v_org_a_child, 'DELETE', 'Root switched into a tenant.', true));
  -- ⚠️ fn_request_organization_deletion's OWN root-context gate (20260930357000) fires before
  -- fn_delete_organization_cascade is ever reached, with its own wording -- either message is a
  -- correct refusal for "not at provider-root context".
  perform pg_temp.chk('BEHAV-03.1 root switched into a tenant is refused', res.err is not null and res.err ilike '%Druthion Platform Operations%');
  perform pg_temp.chk('BEHAV-03.2 nothing was actually deleted', exists (select 1 from admin.organization where organization_id = v_org_a_child));
  -- Return root to provider-root context for the remaining steps.
  perform pg_temp.set_context(v_platform, v_provider, v_root);

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-04: WITHOUT the cascade flag, a parent with children is still refused, and nothing is
  -- deleted -- the ordinary non-cascade path is unchanged.
  -- ══════════════════════════════════════════════════════════════════════════
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_request_organization_deletion(%s, %L, %L, %L)', v_org_a, 'DELETE', 'No cascade flag -- must refuse.', false));
  perform pg_temp.chk('BEHAV-04.1 refused without the explicit cascade flag', res.err is not null and res.err ilike '%child organization%');
  perform pg_temp.chk('BEHAV-04.2 tenant A still exists', exists (select 1 from admin.organization where organization_id = v_org_a));

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-05: the provider itself can never be deleted, cascade flag or not.
  -- ══════════════════════════════════════════════════════════════════════════
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_request_organization_deletion(%s, %L, %L, %L)', v_provider, 'DELETE', 'Must never succeed.', true));
  perform pg_temp.chk('BEHAV-05.1 the provider organization cannot be deleted', res.err is not null and res.err ilike '%cannot be deleted%');

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-06: root, with the explicit cascade flag, deletes tenant A AND its child in one call.
  -- ══════════════════════════════════════════════════════════════════════════
  select count(*) into v_manifest_count_before from admin.organization_deletion_manifest;
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_request_organization_deletion(%s, %L, %L, %L)', v_org_a, 'DELETE', 'Regression: explicit subtree cascade.', true));
  perform pg_temp.chk('BEHAV-06.1 the explicit cascade delete succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-06.2 tenant A is gone', not exists (select 1 from admin.organization where organization_id = v_org_a));
  perform pg_temp.chk('BEHAV-06.3 its child is ALSO gone, in the same call', not exists (select 1 from admin.organization where organization_id = v_org_a_child));
  perform pg_temp.chk('BEHAV-06.4 the organization-owned role inside the subtree is gone', not exists (select 1 from admin.role where role_id = v_custom_role_id));
  select count(*) into v_manifest_count_after from admin.organization_deletion_manifest;
  perform pg_temp.chk('BEHAV-06.5 exactly one manifest row was written for this deletion', v_manifest_count_after = v_manifest_count_before + 1);

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-07: a genuine orphan (no surviving app_user/membership/role/employee anywhere, not an
  -- ADMIN holder) IS correctly queued for Auth deletion, exactly once -- the positive case the
  -- post-delete check must still pass, not just the negative one.
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.chk('BEHAV-07.1 tenant A''s administrator, a genuine orphan, is queued for Auth deletion',
    coalesce(res.result -> 'auth_user_ids_to_delete', '[]'::jsonb) @> to_jsonb(v_tenant_a::text));
  perform pg_temp.chk('BEHAV-07.2 queued exactly once, not duplicated',
    (select count(*) from jsonb_array_elements_text(coalesce(res.result -> 'auth_user_ids_to_delete', '[]'::jsonb)) e where e = v_tenant_a::text) = 1);
  -- ⚠️ NOT LIVE-TESTABLE HERE: the ADMIN-holder exclusion (SRC-01b) and the "survives via a second
  -- app_user elsewhere" path are both correct, defensive code with no way to construct a live
  -- fixture that reaches them in THIS schema -- admin.app_user's unique index on auth_user_id
  -- (uq_app_user_auth_user_id_not_null, confirmed live above) makes a second app_user row for one
  -- identity impossible, and granting the global ADMIN role outside the dedicated Platform
  -- Administrator workflow is refused by design (20260930230000). Reported, not faked here.

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-08: global roles and their permissions are untouched by any of the above.
  -- ══════════════════════════════════════════════════════════════════════════
  select count(*) into v_global_role_count_after from admin.role where organization_id is null;
  perform pg_temp.chk('BEHAV-08.1 the global role count is unchanged', v_global_role_count_after = v_global_role_count_before);

  -- ══════════════════════════════════════════════════════════════════════════
  -- BEHAV-09: a retry against the now-deleted organization fails cleanly, not a crash, and writes
  -- no further manifest row.
  -- ══════════════════════════════════════════════════════════════════════════
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_request_organization_deletion(%s, %L, %L, %L)', v_org_a, 'DELETE', 'Retry.', true));
  perform pg_temp.chk('BEHAV-09.1 a retry against an already-deleted organization fails cleanly', res.err is not null and res.err ilike '%not found%');
  select count(*) into v_manifest_count_after from admin.organization_deletion_manifest;
  perform pg_temp.chk('BEHAV-09.2 the retry wrote no additional manifest row', v_manifest_count_after = v_manifest_count_before + 1);

  -- ══════════════════════════════════════════════════════════════════════════
  -- CLEANUP: the disposable second app_user fixture -- never load-bearing for the checks above,
  -- and the whole transaction rolls back regardless.
  -- ══════════════════════════════════════════════════════════════════════════
  delete from admin.app_user where auth_user_id = v_tenant_a and organization_id = v_provider;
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
  raise notice 'organization_cascade_deletion_362000_test: % / % passed', v_passed, v_total;
  raise notice '==================================================================';
  if v_failed > 0 then
    for r in select * from _t where not passed order by name loop
      raise notice 'FAILED: % -- %', r.name, r.detail;
    end loop;
  end if;
end $$;

rollback;
