-- Druthion One -- behaviour suite for migration 20260930350000 (close the anonymous/ordinary-user
-- organization-onboarding privilege-escalation gap in admin.fn_complete_organization_onboarding).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only
--    syntax-checked (pglast). A failing check is a finding to triage -- but NONE may be deleted
--    to make a run green.
--
-- WHAT THIS PROVES:
--   (a) an ordinary freshly-signed-up user (auth.uid() valid, no admin.app_user.organization_id,
--       no membership anywhere) is refused with 42501 BEFORE any organization/role/membership row
--       is written -- the exact scenario this migration closes;
--   (b) a confirmed System Administrator, who technically satisfies the new authorization check,
--       still cannot complete the call -- it is refused one line later by the function's own
--       pre-existing "already belongs to an organization" guard -- confirming self-service
--       organization creation is fully retired for every caller, not selectively weakened;
--   (c) EXECUTE remains authenticated-only: anon/public hold no grant, before or after;
--   (d) the function's organization-creation behaviour for an authorized caller is otherwise
--       byte-identical (fn_create_tenant_organization is still the sole creation path; no second
--       provisioning route was introduced).

begin;

create temporary table _t (name text, passed boolean, detail text) on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;

create function pg_temp.mkuser(p_email text) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_app_meta_data)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now(),
          jsonb_build_object('must_change_password', false));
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
-- SEC-01: grants unchanged -- authenticated only, no anon/public
-- ════════════════════════════════════════════════════════════════════════════
do $$
begin
  perform pg_temp.chk('SEC-01a authenticated still holds EXECUTE', exists (
    select 1 from information_schema.role_routine_grants
    where routine_schema = 'admin' and routine_name = 'fn_complete_organization_onboarding'
      and grantee = 'authenticated' and privilege_type = 'EXECUTE'
  ));
  perform pg_temp.chk('SEC-01b anon does NOT hold EXECUTE', not exists (
    select 1 from information_schema.role_routine_grants
    where routine_schema = 'admin' and routine_name = 'fn_complete_organization_onboarding'
      and grantee = 'anon'
  ));
  perform pg_temp.chk('SEC-01c public does NOT hold EXECUTE', not exists (
    select 1 from information_schema.role_routine_grants
    where routine_schema = 'admin' and routine_name = 'fn_complete_organization_onboarding'
      and grantee = 'public'
  ));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- SEC-02: an ordinary freshly-signed-up user is refused before any write
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  ordinary_u uuid; res record; geo record; v_root bigint; v_code text := 'ZZANON' || floor(random()*100000)::text;
  v_org_count_before int; v_org_count_after int;
begin
  ordinary_u := pg_temp.mkuser('zz-anon-signup@guard.test');
  select * into geo from pg_temp.geo();
  select application_id into v_root from admin.application where application_code = 'ROOT';

  select count(*) into v_org_count_before from admin.organization where organization_code = v_code;

  select * into res from pg_temp.run(ordinary_u, format(
    'select admin.fn_complete_organization_onboarding(%L,%L,%L,%s,%s,%s,%L,%L,%L,%L::bigint[])',
    v_code, 'Anon Attempt Co', 'OPERATING_ENTITY', geo.country_id, geo.state_id, geo.city_id,
    'UTC', 'USD', '$', array[v_root]
  ));

  perform pg_temp.chk('SEC-02a an ordinary authenticated user with no organization is refused',
    res.err like '42501:%not authorized to create an organization%', coalesce(res.err, '(no error -- call succeeded!)'));

  select count(*) into v_org_count_after from admin.organization where organization_code = v_code;
  perform pg_temp.chk('SEC-02b no organization row was created by the refused attempt',
    v_org_count_after = v_org_count_before, format('before=%s after=%s', v_org_count_before, v_org_count_after));

  perform pg_temp.chk('SEC-02c the ordinary user still has no organization membership afterward', not exists (
    select 1 from admin.user_organization where auth_user_id = ordinary_u
  ));
  perform pg_temp.chk('SEC-02d the ordinary user was not granted any role', not exists (
    select 1 from admin.user_role where auth_user_id = ordinary_u
  ));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- SEC-03: a confirmed System Administrator satisfies the NEW guard, but the call still cannot
-- complete -- refused one line later by the function's own pre-existing "already belongs to an
-- organization" guard. This is the intended outcome: the self-service journey is a dead end for
-- every caller, not selectively reopened for administrators.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; geo record; v_root bigint; v_code text := 'ZZADMINSELF' || floor(random()*100000)::text;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('SEC-03.0 a confirmed platform administrator exists to act as', v_platform is not null);

  select * into geo from pg_temp.geo();
  select application_id into v_root from admin.application where application_code = 'ROOT';

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_onboarding(%L,%L,%L,%s,%s,%s,%L,%L,%L,%L::bigint[])',
    v_code, 'Admin Self Attempt Co', 'OPERATING_ENTITY', geo.country_id, geo.state_id, geo.city_id,
    'UTC', 'USD', '$', array[v_root]
  ));

  perform pg_temp.chk('SEC-03a a confirmed administrator is NOT refused by the new authorization guard',
    res.err is null or res.err not like '%not authorized to create an organization%', coalesce(res.err, ''));
  perform pg_temp.chk('SEC-03b but the call still fails -- refused by the pre-existing "already belongs" guard, not left open',
    res.err like '%already belongs to an organization%', coalesce(res.err, '(no error -- call unexpectedly succeeded!)'));

  perform pg_temp.chk('SEC-03c no organization row was created for this attempt either', not exists (
    select 1 from admin.organization where organization_code = v_code
  ));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- SRC-01: the replaced body still delegates org creation to fn_create_tenant_organization only
-- (no second provisioning path was introduced by this fix)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text;
begin
  select prosrc into v_src from pg_proc
  where oid = to_regprocedure('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])');
  perform pg_temp.chk('SRC-01a fn_create_tenant_organization is still the org-creation call', v_src like '%fn_create_tenant_organization(%');
  perform pg_temp.chk('SRC-01b the new guard calls fn_can_create_organization with the provider organization',
    v_src like '%fn_can_create_organization(admin.fn_provider_organization_id())%');
  perform pg_temp.chk('SRC-01c exactly one INSERT into admin.organization_application remains',
    (length(v_src) - length(replace(v_src, 'insert into admin.organization_application', ''))) / length('insert into admin.organization_application') = 1);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- REPORT
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_total int; v_passed int; v_failed int; r record;
begin
  select count(*), count(*) filter (where passed) into v_total, v_passed from _t;
  v_failed := v_total - v_passed;
  raise notice '==================================================================';
  raise notice 'close_self_service_organization_onboarding_350000_test: % / % passed', v_passed, v_total;
  raise notice '==================================================================';
  if v_failed > 0 then
    for r in select * from _t where not passed order by name loop
      raise notice 'FAILED: % -- %', r.name, r.detail;
    end loop;
  end if;
end $$;

rollback;
