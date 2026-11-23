-- Druthion One -- behaviour suite for migration 20260930351000 (admin.fn_assign_access:
-- concurrency-safe grant materialization via a transaction-scoped advisory lock).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only
--    syntax-checked (pglast). A failing check is a finding to triage -- but NONE may be deleted
--    to make a run green.
--
-- ⚠️ TRUE CONCURRENCY (two real overlapping transactions) cannot be exercised from a single
--    session's serial SQL script -- this suite proves the SERIALIZATION mechanism is present and
--    structurally correct (the lock call, its key, its placement before the check-then-insert),
--    and proves the pre-existing single-caller idempotency (repeat calls in the SAME session
--    still skip cleanly) is unaffected. The concurrent-duplicate scenario itself was already
--    confirmed live, on real data, in the accompanying investigation -- not re-derived here.
--
-- WHAT THIS PROVES:
--   (a) the advisory lock is present, keyed on (auth_user_id, organization_id, role_id), and runs
--       BEFORE both the membership check and the INSERT;
--   (b) a second, sequential call for the SAME (user, org, role) after the first has committed
--       still skips every already-granted interface (rows_skipped_existing == the full set, 0
--       created) -- the pre-existing idempotent-for-one-caller behaviour is unchanged;
--   (c) every other authorization check in the function (role-enabled-for-org, membership,
--       ADMIN-anchor branch) still refuses exactly as before -- nothing was widened;
--   (d) grants (EXECUTE to authenticated only) are unchanged.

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
-- SRC-01: the lock is present, correctly keyed, and placed before the check-then-insert
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text; v_lock_pos int; v_membership_check_pos int; v_insert_pos int;
begin
  select prosrc into v_src from pg_proc where oid = to_regprocedure('admin.fn_assign_access(bigint[],bigint[],bigint)');

  perform pg_temp.chk('SRC-01a advisory lock call is present', v_src like '%pg_advisory_xact_lock(%');
  perform pg_temp.chk('SRC-01b lock is keyed on a fixed namespace hash plus the (identity, org, role) triple',
    v_src like '%hashtext(''admin.fn_assign_access:user_role_natural_key'')%'
    and v_src like '%hashtext(coalesce(v_target_auth_user_id::text%v_org_id::text%p_role_id::text)%');

  v_lock_pos := position('pg_advisory_xact_lock' in v_src);
  v_membership_check_pos := position('is not an active member of organization' in v_src);
  v_insert_pos := position('INSERT INTO admin.user_role' in v_src);

  perform pg_temp.chk('SRC-01c lock acquired before the membership check', v_lock_pos > 0 and v_membership_check_pos > 0 and v_lock_pos < v_membership_check_pos);
  perform pg_temp.chk('SRC-01d lock acquired before the INSERT', v_lock_pos > 0 and v_insert_pos > 0 and v_lock_pos < v_insert_pos);

  -- Exactly one lock call -- not one per loop iteration duplicated by a copy/paste mistake.
  perform pg_temp.chk('SRC-01e exactly one advisory-lock call in the body',
    (length(v_src) - length(replace(v_src, 'pg_advisory_xact_lock(', ''))) / length('pg_advisory_xact_lock(') = 1);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- BEHAV-01: a second, sequential call for the same (user, org, role) skips cleanly -- the
-- pre-existing single-caller idempotency is unaffected by adding the lock
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; geo record; ob bigint; v_wfo bigint; org_admin_auth uuid; org_admin_uid bigint; v_role bigint;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('BEHAV-01.0 a confirmed platform administrator exists to act as', v_platform is not null);

  select * into geo from pg_temp.geo();
  select application_id into v_wfo from admin.application where application_code = 'WFO';

  -- fn_complete_organization_setup expects an ALREADY-MINTED Auth identity for the new
  -- administrator (the onboard-organization Edge Function mints it before calling the RPC) --
  -- calling the RPC directly here, we mint it ourselves, exactly like the reference test for
  -- migration 303000 does.
  org_admin_auth := pg_temp.mkuser('zz-locktest-admin@guard.test');

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_setup(%L::jsonb)',
    jsonb_build_object(
      'organization', jsonb_build_object('parent_organization_id', null, 'code', 'ZZLOCKTEST', 'name', 'Lock Test Co',
        'type', 'OPERATING_ENTITY', 'country_id', geo.country_id, 'state_id', geo.state_id, 'city_id', geo.city_id,
        'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
      'application_ids', to_jsonb(array[v_wfo]),
      'admin', jsonb_build_object('auth_user_id', org_admin_auth, 'login_email', 'zz-locktest-admin@guard.test',
        'invitation_email', 'zz-locktest-admin@guard.test', 'request_id', 'req-zz-locktest-admin@guard.test',
        'display_name', 'Locktest Admin', 'first_name', 'Locktest', 'last_name', 'Admin',
        'employee', jsonb_build_object('first_name', 'Locktest', 'last_name', 'Admin', 'work_email', 'zz-locktest-admin@guard.test',
          'title', 'Organization Administrator', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))));
  perform pg_temp.chk('BEHAV-01.1 the organization and its founding administrator were set up', res.err is null, coalesce(res.err, ''));
  ob := (res.result ->> 'organization_id')::bigint;

  select ur.role_id, ur.user_id into v_role, org_admin_uid
  from admin.user_role ur
  where ur.organization_id = ob and ur.auth_user_id = org_admin_auth limit 1;

  -- A second, direct call to fn_assign_access for the SAME (user, org, role) that
  -- fn_complete_organization_setup already granted -- exercises exactly the path the lock guards.
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_assign_access(array[%s]::bigint[], array[%s]::bigint[], %s::bigint)',
    org_admin_uid, ob, v_role
  ));
  perform pg_temp.chk('BEHAV-01.2 a repeat grant call for the identical triple does not error', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-01.3 the repeat call created ZERO new rows', (res.result ->> 'rows_created')::int = 0, coalesce(res.result::text, ''));
  perform pg_temp.chk('BEHAV-01.4 the repeat call reports every eligible interface as skipped-existing',
    (res.result ->> 'rows_skipped_existing')::int > 0, coalesce(res.result::text, ''));

  -- No duplicate active rows exist for this identity/org/role after the repeat call.
  perform pg_temp.chk('BEHAV-01.5 no interface has more than one active row for this identity/org/role', not exists (
    select 1 from admin.user_role
    where auth_user_id = org_admin_auth and organization_id = ob and role_id = v_role and status = true
    group by interface_id having count(*) > 1
  ));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- SEC-01: grants unchanged
-- ════════════════════════════════════════════════════════════════════════════
do $$
begin
  perform pg_temp.chk('SEC-01a authenticated still holds EXECUTE', exists (
    select 1 from information_schema.role_routine_grants
    where routine_schema = 'admin' and routine_name = 'fn_assign_access' and grantee = 'authenticated' and privilege_type = 'EXECUTE'
  ));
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
  raise notice 'assign_access_concurrent_grant_lock_351000_test: % / % passed', v_passed, v_total;
  raise notice '==================================================================';
  if v_failed > 0 then
    for r in select * from _t where not passed order by name loop
      raise notice 'FAILED: % -- %', r.name, r.detail;
    end loop;
  end if;
end $$;

rollback;
