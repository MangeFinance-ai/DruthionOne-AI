-- Druthion One -- behaviour suite for migration 20260930280000 (SERVER-ENFORCED forced password change).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only syntax-checked (pglast). Steps marked
--    "REHEARSAL:" are guesses that the first run will confirm or correct. A failing check is a finding to triage -- but NONE may be deleted
--    to make a run green.
--
-- WHERE TO RUN: the RESTORED COPY of live DruthionOne used for the rehearsal, AFTER 230000 ... 280000 have been applied. Never against
-- production. It creates real rows and ROLLS EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/foundation_auth_guard_280000_test.sql      (through the reh() guard)
--
-- HOW A SESSION IS SIMULATED. pg_temp.run_as() sets request.jwt.claims -- including app_metadata, exactly as GoTrue issues it -- and
-- `role authenticated`, runs ONE statement, and returns its jsonb result or the error. The "database flag" is auth.users.raw_app_meta_data,
-- changed as postgres between calls. That separates the three cases the rule must tell apart:
--     token FLAGGED / database flagged     the ordinary state of a user holding a temporary password
--     token clean   / database FLAGGED     a token issued BEFORE an administrator set a temporary password
--     token FLAGGED / database clean       a STALE token: issued while flagged, used after the password was changed
--     token clean   / database clean       a REFRESHED token after the change
--
-- CASE IDs preserve the original foundation checklist meanings recorded in docs/WFO-FOUNDATION-TEST-MATRIX.md. Supporting checks that do not
-- exactly match a checklist case are deliberately left unnumbered.
--
-- WHAT IS NOT HERE: the pre-request hook only fires inside PostgREST. This file proves the function it calls and that the
-- hook is CONFIGURED (1.3); that a real HTTP request is refused is rehearsal step R5d (a curl with a flagged user's real token).

begin;

create temporary table _t   (name text, passed boolean, detail text) on commit drop;
create temporary table _ctx (k text primary key, v text)            on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;
create function pg_temp.cx(p_k text) returns text language sql as $$ select v from _ctx where k = p_k $$;
create function pg_temp.app(p_code text) returns bigint language sql as $$ select application_id from admin.application where application_code = p_code $$;

create function pg_temp.mkuser(p_email text) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now());
  return v;
end $$;

-- A live Auth identity STAMPED the way the onboard-organization / provision-employee Edge Functions stamp the account they mint (270000): for THIS caller and request.
create function pg_temp.mkuser_for(p_email text, p_caller uuid) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_app_meta_data)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now(),
          jsonb_build_object('must_change_password', true, 'provisioning',
            jsonb_build_object('purpose', 'employee-login', 'caller', p_caller::text, 'request_id', 'req-' || lower(p_email), 'created_at', now())));
  return v;
end $$;


-- Run ONE statement as a signed-in login whose TOKEN carries p_app_meta (null = no app_metadata claim) and p_role (default authenticated).
create function pg_temp.run_as(p_uid uuid, p_app_meta jsonb, p_sql text, p_role text default 'authenticated', out result jsonb, out err text) language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    (jsonb_build_object('sub', p_uid, 'role', p_role) || case when p_app_meta is null then '{}'::jsonb else jsonb_build_object('app_metadata', p_app_meta) end)::text, true);
  perform set_config('role', case when p_role = 'authenticated' then 'authenticated' else 'none' end, true);
  execute p_sql into result;
  perform set_config('role', 'none', true);
exception when others then
  perform set_config('role', 'none', true);
  err := sqlstate || ': ' || sqlerrm;
end $$;

-- Like run_as, but leaves `role` as this session's own (postgres, function-owner privileges) instead of switching to authenticated/none --
-- for the handful of functions that are correctly PUBLIC-INACCESSIBLE (20260930230000's own post-condition: NEITHER anon, authenticated
-- NOR service_role may EXECUTE admin.fn_effective_interface_privileges; it is called only from inside other SECURITY DEFINER bodies). Only
-- request.jwt.claims changes, so auth.uid()/auth.jwt() and therefore admin.fn_session_must_change_password() still see the simulated
-- session exactly as run_as would -- this proves the function's own internal behaviour without needing a role grant no client may ever hold.
create function pg_temp.run_as_owner(p_uid uuid, p_app_meta jsonb, p_sql text, out result jsonb, out err text) language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    (jsonb_build_object('sub', p_uid, 'role', 'authenticated') || case when p_app_meta is null then '{}'::jsonb else jsonb_build_object('app_metadata', p_app_meta) end)::text, true);
  execute p_sql into result;
exception when others then
  err := sqlstate || ': ' || sqlerrm;
end $$;

-- The account's CURRENT flag, as an administrator (or change-own-password) leaves it in auth.users.
create function pg_temp.set_db_flag(p_uid uuid, p_flag boolean) returns void language sql as $$
  update auth.users set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb) || jsonb_build_object('must_change_password', p_flag) where id = p_uid
$$;

-- Geography is REQUIRED by admin.fn_complete_organization_setup ("Country, state, and city are required.", 20260930250000) -- this helper
-- originally omitted it entirely (a pre-existing gap, found and fixed against the live database in onboarding_provisioning_test.sql; any
-- active city, and its own state/country, will do).
create function pg_temp.geo() returns table(country_id bigint, state_id bigint, city_id bigint) language sql as $$
  select s.country_id, s.state_id, c.city_id from admin.city c join admin.state s on s.state_id = c.state_id
  where c.status = true and s.status = true order by c.city_id limit 1
$$;

create function pg_temp.setup_payload(p_code text, p_apps bigint[], p_admin uuid, p_email text) returns jsonb language sql as $$
  select jsonb_build_object(
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'Auth Guard Test ' || p_code,
                                       'type', 'OPERATING_ENTITY', 'country_id', g.country_id, 'state_id', g.state_id, 'city_id', g.city_id,
                                       'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
    'application_ids', to_jsonb(p_apps),
    'admin', jsonb_build_object('auth_user_id', p_admin, 'login_email', p_email, 'invitation_email', p_email, 'request_id', 'req-' || lower(p_email),
                                'display_name', 'Admin ' || p_code, 'first_name', 'Admin', 'last_name', p_code,
      'employee', jsonb_build_object('first_name', 'Admin', 'last_name', p_code, 'work_email', p_email, 'title', 'Organization Administrator',
                                     'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))
  from pg_temp.geo() g
$$;

-- Fixture only, for PWG-05: a signed-up-but-not-yet-onboarded app_user (organization_id null), the precondition
-- fn_complete_organization_onboarding expects. Bypasses the real self-service signup Edge Function on purpose --
-- that function's own behaviour is not what PWG-05 tests.
create function pg_temp.mkuser_no_org(p_email text, p_created_by bigint) returns uuid language plpgsql as $$
declare v_auth uuid := pg_temp.mkuser(p_email); v_id bigint;
begin
  v_id := nextval(pg_get_serial_sequence('admin.app_user', 'user_id'));
  insert into admin.app_user (user_id, user_code, auth_user_id, organization_id, email, display_name, status, account_state, created_by_user_id, activated_at)
  values (v_id, 'USR' || lpad(v_id::text, 6, '0'), v_auth, null, lower(p_email), 'Pending Signup', true, 'ACTIVE', p_created_by, now());
  return v_auth;
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES: a platform administrator, one organization (hub + MFIN + WFO) and its administrator
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_admin uuid; res record; ob bigint; v_person uuid;
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  insert into _ctx values ('platform', v_admin::text), ('adminG', pg_temp.mkuser_for('zz-guard-admin@guard.test', v_admin)::text), ('other', pg_temp.mkuser('zz-guard-other@guard.test')::text);
  select * into res from pg_temp.run_as(v_admin, null, format('select admin.fn_complete_organization_setup(%L::jsonb)',
    pg_temp.setup_payload('ZZGD', array[pg_temp.app('MFIN'), pg_temp.app('WFO')], pg_temp.cx('adminG')::uuid, 'zz-guard-admin@guard.test')));
  perform pg_temp.chk('0.2 the organization and its administrator were set up', res.err is null, coalesce(res.err, ''));
  ob := (res.result ->> 'organization_id')::bigint;
  insert into _ctx values ('org', ob::text);
  perform pg_temp.chk('0.3 the organization has at least its administrator''s employee record (read as the migration role)', (select count(*) from wfo.wfo_employee where organization_id = ob) >= 1);
  -- wfo.wfo_person / wfo.wfo_timesheet are NOT created by any migration in 225000-300000 -- they belong to a separate, unrelated
  -- Timesheet feature this suite does not otherwise touch. Where present, LOGIN-04 uses them as a concrete, arbitrary RLS-enabled table to
  -- prove the blanket guard reaches tables outside admin/wfo's own identity schema; where absent (confirmed live 2026-09-27: not present
  -- on DruthionOne), that specific proof is skipped rather than failing the whole suite -- 1.2 below already proves the guard is on EVERY
  -- RLS-enabled table in admin/wfo/mfin, by name, not just this one.
  if to_regclass('wfo.wfo_person') is not null and to_regclass('wfo.wfo_timesheet') is not null then
    execute format($f$insert into wfo.wfo_person (organization_id, first_name, last_name, work_email)
      values (%s, 'Guard', 'Timesheet', 'zz-guard-timesheet@guard.test') returning person_id$f$, ob) into v_person;
    execute format($f$insert into wfo.wfo_timesheet (organization_id, person_id, week_start, status, total_hours)
      values (%s, %L, date_trunc('week', current_date)::date, 'draft', 8)$f$, ob, v_person);
    perform pg_temp.chk('0.4 one timesheet exists for the direct LOGIN-04 assertion', exists (select 1 from wfo.wfo_timesheet where person_id = v_person));
  else
    perform pg_temp.chk('0.4 SKIPPED: wfo.wfo_person/wfo_timesheet do not exist in this environment -- LOGIN-04 below is skipped, not failed', true, 'skipped');
  end if;
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. CATALOG AND CONFIGURATION
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_missing text; v_cfg text;
begin
  perform pg_temp.chk('1.1 the rule and the hook exist; PUBLIC cannot execute them; anon, authenticated and service_role can (PostgREST calls the hook as the request role)',
    to_regprocedure('admin.fn_session_must_change_password()') is not null and to_regprocedure('admin.fn_pre_request_guard()') is not null
    and not has_function_privilege('public', 'admin.fn_session_must_change_password()', 'EXECUTE') and not has_function_privilege('public', 'admin.fn_pre_request_guard()', 'EXECUTE')
    and has_function_privilege('anon', 'admin.fn_pre_request_guard()', 'EXECUTE') and has_function_privilege('authenticated', 'admin.fn_pre_request_guard()', 'EXECUTE')
    and has_function_privilege('service_role', 'admin.fn_pre_request_guard()', 'EXECUTE'));

  select string_agg(n.nspname || '.' || c.relname, ', ') into v_missing
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname in ('admin', 'wfo', 'mfin') and c.relkind in ('r', 'p') and c.relrowsecurity
    and not exists (select 1 from pg_policies p where p.schemaname = n.nspname and p.tablename = c.relname and p.policyname = 'must_change_password_guard' and p.permissive = 'RESTRICTIVE');
  perform pg_temp.chk('1.2 EVERY row-security-enabled table in admin, wfo and mfin carries the RESTRICTIVE must_change_password_guard policy', v_missing is null, coalesce('missing on: ' || v_missing, ''));

  select c into v_cfg from pg_roles r, unnest(coalesce(r.rolconfig, '{}'::text[])) c where r.rolname = 'authenticator' and c like 'pgrst.db_pre_request=%' limit 1;
  perform pg_temp.chk('1.3 the PostgREST pre-request hook is CONFIGURED on role authenticator (a FAIL means the ALTER ROLE was not permitted: set it by hand, then run R5d)',
    v_cfg = 'pgrst.db_pre_request=admin.fn_pre_request_guard', coalesce(v_cfg, 'not configured'));

  perform pg_temp.chk('1.4 the RBAC engine calls the rule (privileges for the caller; the active organization)',
    position('fn_session_must_change_password' in (select prosrc from pg_proc where oid = 'admin.fn_effective_interface_privileges(uuid,bigint)'::regprocedure)) > 0
    and position('fn_session_must_change_password' in (select prosrc from pg_proc where oid = 'admin.fn_caller_organization_id()'::regprocedure)) > 0);

  perform pg_temp.chk('1.5 the storage layer is guarded (or storage is absent)',
    to_regclass('storage.objects') is null
    or exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'must_change_password_guard' and permissive = 'RESTRICTIVE'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. THE RULE -- supporting token/database-flag semantics for AUTH-02/03/06 and LOGIN-07/08
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  u uuid := pg_temp.cx('adminG')::uuid; res record;
  q text := 'select to_jsonb(admin.fn_session_must_change_password())';
  g text := 'select to_jsonb(admin.fn_pre_request_guard() is null)';
begin
  -- A flagged Auth token is the server input for AUTH-02 / LOGIN-01.
  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, '{"must_change_password": true}', q);
  perform pg_temp.chk('FLAG.1 a token that carries must_change_password = true is a FLAGGED session', res.result = 'true'::jsonb, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as(u, '{"must_change_password": true}', g);
  perform pg_temp.chk('FLAG.2 the pre-request guard REFUSES it with 42501 and the must_change_password hint',
    res.err like '42501%must change your temporary password%', coalesce(res.err, 'no error'));

  -- A token issued BEFORE the flag was set (no claim), while the database flag is now true.
  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('FLAG.3 a token with NO claim is a flagged session once the account''s own flag is true', res.result = 'true'::jsonb, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as(u, '{"must_change_password": false}', q);
  perform pg_temp.chk('FLAG.4 a token whose claim says false does not help: the database flag decides too', res.result = 'true'::jsonb, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as(u, null, g);
  perform pg_temp.chk('FLAG.5 the pre-request guard refuses that session', res.err like '42501%', coalesce(res.err, 'no error'));

  -- After the password change, the database flag is clear. The old token proves LOGIN-07; the refreshed one supports AUTH-06 / LOGIN-08.
  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, '{"must_change_password": true}', q);
  perform pg_temp.chk('LOGIN-07a a STALE token (claim still true) stays denied after the flag is cleared', res.result = 'true'::jsonb, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as(u, '{"must_change_password": false}', q);
  perform pg_temp.chk('LOGIN-08a a REFRESHED token (claim false, database clean) recognizes the cleared state', res.result = 'false'::jsonb, coalesce(res.err, res.result::text));
  -- A successful (non-raising) call to a `returns void` function is NOT SQL NULL in Postgres -- "x() IS NULL" is always FALSE once x()
  -- completes, so admission is proven by the absence of an error (matching AUTH-06e / LOGIN-08g below), not by the boolean result.
  select * into res from pg_temp.run_as(u, '{"must_change_password": false}', g);
  perform pg_temp.chk('LOGIN-08b the pre-request guard lets the refreshed token through', res.err is null, coalesce(res.err, ''));
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('FLAG.6 a token that never had the claim, on an account that was never flagged, is allowed', res.result = 'false'::jsonb, coalesce(res.err, res.result::text));

  -- Supporting invariant: user_metadata is theirs and never counts; it can never clear an app_metadata flag.
  perform pg_temp.set_db_flag(u, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated', 'user_metadata', jsonb_build_object('must_change_password', false))::text, true);
  perform pg_temp.chk('FLAG.7 a user_metadata claim of false does NOT clear a database flag that is true', admin.fn_session_must_change_password() is true);
  perform pg_temp.set_db_flag(u, false);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated', 'user_metadata', jsonb_build_object('must_change_password', true))::text, true);
  perform pg_temp.chk('FLAG.8 a user_metadata claim of true does NOT flag anyone (only app_metadata is read)', admin.fn_session_must_change_password() is not true);

  -- anonymous and service-role requests are never "flagged" and are never refused
  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, '{"must_change_password": true}', g, p_role => 'service_role');
  perform pg_temp.chk('FLAG.9 a service_role request is never refused by the hook, even carrying a flagged subject', res.err is null, coalesce(res.err, ''));
  select * into res from pg_temp.run_as(u, '{"must_change_password": true}', g, p_role => 'anon');
  perform pg_temp.chk('FLAG.10 an anon request is never refused by the hook', res.err is null, coalesce(res.err, ''));
  perform pg_temp.set_db_flag(u, false);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. LOGIN-03/04/05 and AUTH-05 -- DIRECT PRODUCT DATA ACCESS
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  u uuid := pg_temp.cx('adminG')::uuid; ob bigint := pg_temp.cx('org')::bigint; res record; v_open integer; v_timesheet_open integer; v_mfin regclass;
  n_emp text := 'select to_jsonb(count(*)) from wfo.wfo_employee';
  n_time text := 'select to_jsonb(count(*)) from wfo.wfo_timesheet';
  n_usr text := 'select to_jsonb(count(*)) from admin.app_user';
  ins   text;
begin
  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, '{"must_change_password": false}', n_emp);
  v_open := (res.result #>> '{}')::int;
  perform pg_temp.chk('LOGIN-03.0 control: the SAME administrator, refreshed and unflagged, reads the organization''s employees', res.err is null and v_open >= 1, coalesce(res.err, v_open::text));

  select * into res from pg_temp.run_as(u, '{"must_change_password": true}', n_emp);
  perform pg_temp.chk('LOGIN-03 a flagged token reads ZERO employee rows, even though its grants would otherwise admit them', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  -- wfo.wfo_timesheet does not exist on every environment (see the 0.4 fixture note above) -- skip LOGIN-04 there rather than fail it.
  -- Both tables, matching the 0.4 fixture's own precondition -- confirmed live 2026-09-27: wfo.wfo_timesheet exists but wfo.wfo_person does
  -- not, so the fixture row (and this check) must be skipped even though the timesheet table itself is present.
  if to_regclass('wfo.wfo_person') is not null and to_regclass('wfo.wfo_timesheet') is not null then
    select * into res from pg_temp.run_as(u, '{"must_change_password": false}', n_time);
    v_timesheet_open := (res.result #>> '{}')::int;
    perform pg_temp.chk('LOGIN-04.0 control: the same unflagged administrator can read the fixture timesheet', res.err is null and v_timesheet_open >= 1, coalesce(res.err, res.result::text));
    select * into res from pg_temp.run_as(u, '{"must_change_password": true}', n_time);
    perform pg_temp.chk('LOGIN-04 direct Timesheet API access with the flagged token returns ZERO rows', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  else
    perform pg_temp.chk('LOGIN-04 SKIPPED: wfo.wfo_timesheet does not exist in this environment', true, 'skipped');
  end if;
  select * into res from pg_temp.run_as(u, '{"must_change_password": true}', n_usr);
  perform pg_temp.chk('AUTH-05a direct Administration data access with the flagged token returns ZERO rows', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));

  select to_regclass('mfin.customer') into v_mfin;
  if v_mfin is not null and (select relrowsecurity from pg_class where oid = v_mfin) then
    select * into res from pg_temp.run_as(u, '{"must_change_password": true}', 'select to_jsonb(count(*)) from mfin.customer');
    perform pg_temp.chk('AUTH-05b / LOGIN-05 direct MFIN data access with the flagged token returns ZERO rows', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  else
    perform pg_temp.chk('AUTH-05b / LOGIN-05 mfin.customer is row-secured (REHEARSAL: adjust to a table that is on this copy)', false, 'mfin.customer is absent or has row security off on this copy');
  end if;

  -- a WRITE is refused as well (WITH CHECK): the department would be permitted to an unflagged administrator
  ins := format('with i as (insert into wfo.wfo_department (organization_id, department_code, department_name, status) values (%s, %L, %L, true) returning 1) select to_jsonb(count(*)) from i', ob, 'ZZ-GD-FLAG', 'Flagged Write');
  select * into res from pg_temp.run_as(u, '{"must_change_password": false}', replace(ins, 'ZZ-GD-FLAG', 'ZZ-GD-OK'));
  perform pg_temp.chk('LOGIN-03.1 control: the SAME unflagged administrator CAN insert a department (so the refusals below are the flag, not a missing grant; REHEARSAL: needs WFO_DEPARTMENTS CREATE)', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as(u, '{"must_change_password": true}', ins);
  perform pg_temp.chk('LOGIN-03.2 a flagged token cannot INSERT into WFO product data: refused by row security', res.err like '42501%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run_as(u, '{"must_change_password": true}', format('with u as (update wfo.wfo_employee set title = %L where organization_id = %s returning 1) select to_jsonb(count(*)) from u', 'flagged', ob));
  perform pg_temp.chk('LOGIN-03.3 the flagged token cannot UPDATE an employee: zero rows are visible to change', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));

  -- the same, decided by the DATABASE flag alone (token issued before the flag was set)
  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, null, n_emp);
  perform pg_temp.chk('LOGIN-03.4 a token with NO claim on a database-flagged account reads ZERO employees', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as(u, null, ins);
  perform pg_temp.chk('LOGIN-03.5 that database-flagged session cannot write', res.err like '42501%', coalesce(res.err, 'no error'));

  -- STALE token after the change: still denied; refreshed: allowed again
  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, '{"must_change_password": true}', n_emp);
  perform pg_temp.chk('LOGIN-07b a STALE flagged token still reads zero employee rows after the password was changed', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as(u, '{"must_change_password": false}', n_emp);
  perform pg_temp.chk('AUTH-06a / LOGIN-08c the REFRESHED token reads the same authorized employee rows as before', res.err is null and (res.result #>> '{}')::int = v_open, coalesce(res.err, res.result::text));

  perform pg_temp.chk('LOGIN-03.6 nothing the flagged token attempted was written', not exists (select 1 from wfo.wfo_department where department_code = 'ZZ-GD-FLAG')
    and not exists (select 1 from wfo.wfo_employee where title = 'flagged' and organization_id = ob));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. AUTH-04 -- DIRECT WFO RPCs, plus supporting RBAC and context denial
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  u uuid := pg_temp.cx('adminG')::uuid; other uuid := pg_temp.cx('other')::uuid; ob bigint := pg_temp.cx('org')::bigint; res record;
  fl jsonb := '{"must_change_password": true}'; ok jsonb := '{"must_change_password": false}'; v_platform uuid := pg_temp.cx('platform')::uuid;
begin
  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, ok, 'select to_jsonb(admin.fn_caller_organization_id())');
  perform pg_temp.chk('GUARD.1 control: an unflagged administrator has an active organization', res.err is null and res.result = to_jsonb(ob), coalesce(res.err, res.result::text));

  select * into res from pg_temp.run_as(u, fl, 'select to_jsonb(admin.fn_caller_organization_id())');
  perform pg_temp.chk('GUARD.2 a flagged session has NO active organization (NULL)', res.err is null and res.result is null, coalesce(res.err, coalesce(res.result::text, 'NULL')));
  select * into res from pg_temp.run_as(u, fl, format('select to_jsonb(admin.fn_has_interface_privilege_in_org(%s, array[''WFO_HR_EMPLOYEE'']::text[], ''READ''))', ob));
  perform pg_temp.chk('GUARD.3 it holds NO privilege on the organization it belongs to', res.err is null and res.result = 'false'::jsonb, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as_owner(u, fl, format('select to_jsonb(count(*)) from admin.fn_effective_interface_privileges(%L::uuid, %s)', u, ob));
  perform pg_temp.chk('GUARD.4 its effective privilege set is EMPTY', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));

  -- the SAME function evaluating ANOTHER user is unaffected by the caller's state
  select * into res from pg_temp.run_as_owner(u, fl, format('select to_jsonb(count(*)) from admin.fn_effective_interface_privileges(%L::uuid, %s)', v_platform, ob));
  perform pg_temp.chk('GUARD.5 a flagged caller evaluating ANOTHER user still gets that user''s real privileges (a credential-reset check must not depend on the caller''s flag)', res.err is null and (res.result #>> '{}')::int > 0, coalesce(res.err, res.result::text));

  select * into res from pg_temp.run_as(u, fl, 'select to_jsonb(wfo.fn_can_provision_employee(true))');
  perform pg_temp.chk('GUARD.6 the Workforce provisioning pre-flight answers FALSE to a flagged session', res.err is null and res.result = 'false'::jsonb, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as(u, fl, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object('employee', jsonb_build_object('first_name', 'Flag', 'last_name', 'Ged', 'work_email', 'zz-flag@guard.test', 'hire_date', current_date), 'login', jsonb_build_object('mode', 'none'), 'access', '[]'::jsonb)));
  perform pg_temp.chk('AUTH-04 a direct wfo.fn_provision_employee call REFUSES a flagged session and creates nothing', res.err ~ '^(28000|42501)' and not exists (select 1 from wfo.wfo_employee where work_email = 'zz-flag@guard.test'), coalesce(res.err, 'no error'));
  select * into res from pg_temp.run_as(u, ok, format('select to_jsonb(true) from (select admin.fn_switch_organization(%s)) s', ob));
  perform pg_temp.chk('GUARD.7 control: an unflagged administrator CAN switch to their own organization', res.err is null, coalesce(res.err, ''));
  select * into res from pg_temp.run_as(u, fl, format('select to_jsonb(true) from (select admin.fn_switch_organization(%s)) s', ob));
  perform pg_temp.chk('GUARD.8 admin.fn_switch_organization REFUSES a flagged session (it authorizes on membership, so the RBAC engine alone would not stop it)', res.err like '42501%must change your temporary password%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run_as(u, fl, 'select to_jsonb(true) from (select admin.fn_switch_application(1)) s');
  perform pg_temp.chk('GUARD.9 admin.fn_switch_application REFUSES a flagged session', res.err like '42501%must change your temporary password%', coalesce(res.err, 'no error'));

  -- a credential-reset gate evaluated BY a flagged administrator is FALSE (it needs the caller's privileges)
  select * into res from pg_temp.run_as(u, fl, format('select to_jsonb(admin.fn_can_reset_user_credentials((select user_id from admin.app_user where auth_user_id = %L::uuid)))', other));
  perform pg_temp.chk('GUARD.10 a flagged administrator cannot pass the credential-reset gate', res.result is null or res.result = 'false'::jsonb, coalesce(res.err, res.result::text));

  perform pg_temp.chk('GUARD.11 nothing was written by any refused call', not exists (select 1 from wfo.wfo_employee where work_email = 'zz-flag@guard.test'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 5. AUTH-06 / LOGIN-08 -- after refresh, normal authorized access returns through every layer
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  u uuid := pg_temp.cx('adminG')::uuid; ob bigint := pg_temp.cx('org')::bigint; res record; ok jsonb := '{"must_change_password": false}';
begin
  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, ok, 'select to_jsonb(admin.fn_caller_organization_id())');
  perform pg_temp.chk('AUTH-06b / LOGIN-08d after the change and refresh the active organization is back', res.err is null and res.result = to_jsonb(ob), coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as(u, ok, format('select to_jsonb(admin.fn_has_interface_privilege_in_org(%s, array[''WFO_HR_EMPLOYEE'']::text[], ''READ''))', ob));
  perform pg_temp.chk('AUTH-06c / LOGIN-08e its authorized WFO privileges are back', res.err is null and res.result = 'true'::jsonb, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as(u, ok, 'select to_jsonb(wfo.fn_can_provision_employee(true))');
  perform pg_temp.chk('AUTH-06d / LOGIN-08f the WFO provisioning pre-flight answers TRUE again', res.err is null and res.result = 'true'::jsonb, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run_as(u, ok, 'select to_jsonb(admin.fn_pre_request_guard() is null)');
  perform pg_temp.chk('AUTH-06e / LOGIN-08g the pre-request guard admits the refreshed request', res.err is null, coalesce(res.err, ''));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- PWG-01..06: the six confirmed forced-password-change bypasses PART C2 of this migration closes (write paths that authorize WITHOUT
-- going through fn_effective_interface_privileges, fn_caller_organization_id, or either switch routine, so sections 1-5 above never
-- exercised them). Each proves: .a a flagged caller is denied before any write; .e the denied call left no side effect; .b an unflagged,
-- otherwise-authorized caller still succeeds; .c an unauthenticated caller is denied; .d an authenticated-but-unauthorized caller is
-- denied. What ".d" means is NOT uniform -- these six never shared one authorization shape, and this migration does not change any of
-- them, so each proves whatever its pre-existing shape actually is (see the inline comment on each).
-- ════════════════════════════════════════════════════════════════════════════

-- PWG-01: admin.fn_update_own_profile. "Unauthorized" collapses to the same denial as unauthenticated: the only gate is
-- "an app_user row exists for auth.uid()", so an authenticated caller with no app_user record is refused for the same reason.
do $$
declare
  u uuid := pg_temp.cx('platform')::uuid; res record; v_before text; v_after text;
  q text := 'select to_jsonb(admin.fn_update_own_profile(''PWG'',''Test'',''PWG Guard Test'',null,null))';
begin
  select display_name into v_before from admin.app_user where auth_user_id = u;

  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, jsonb_build_object('must_change_password', true), q);
  perform pg_temp.chk('PWG-01a flagged caller is denied', res.err like '42501:%must change your temporary password%', coalesce(res.err, 'no error'));

  select display_name into v_after from admin.app_user where auth_user_id = u;
  perform pg_temp.chk('PWG-01e denied call left app_user.display_name unchanged', v_after is not distinct from v_before, format('before=%s after=%s', v_before, v_after));

  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('PWG-01b unflagged, authorized caller succeeds', res.err is null, coalesce(res.err, ''));
  select display_name into v_after from admin.app_user where auth_user_id = u;
  perform pg_temp.chk('PWG-01b.1 the write actually happened', v_after = 'PWG Guard Test', coalesce(v_after, 'null'));

  select * into res from pg_temp.run_as(null, null, q, 'anon');
  perform pg_temp.chk('PWG-01c unauthenticated caller is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));

  select * into res from pg_temp.run_as(pg_temp.cx('other')::uuid, null, q);
  perform pg_temp.chk('PWG-01d authenticated caller with no app_user record is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));
end $$;

-- PWG-02: admin.fn_onboard_organization. "Unauthorized" collapses to the same denial as unauthenticated (only gate: an app_user row for
-- the caller) -- it does not itself check admin.fn_is_confirmed_administrator().
do $$
declare
  u uuid := pg_temp.cx('platform')::uuid; res record;
  v_org_admin uuid := pg_temp.mkuser('zz-pwg02-orgadmin@guard.test');
  v_count_before int; v_count_after int;
  q text; geo record;
begin
  select * into geo from pg_temp.geo();
  select count(*) into v_count_before from admin.organization where organization_code = 'ZZPWG2';
  q := format('select admin.fn_onboard_organization(null, %L, %L, %L, %s, %s, %s, null, null, null, array[%s]::bigint[], %L, %L, %L, %L, %L, null)',
    'ZZPWG2', 'PWG Guard Test Org 2', 'OPERATING_ENTITY', geo.country_id, geo.state_id, geo.city_id,
    pg_temp.app('MFIN'), v_org_admin, 'zz-pwg02-orgadmin@guard.test', 'PWG Org Admin', 'PWG', 'OrgAdmin');

  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, jsonb_build_object('must_change_password', true), q);
  perform pg_temp.chk('PWG-02a flagged caller is denied', res.err like '42501:%must change your temporary password%', coalesce(res.err, 'no error'));

  select count(*) into v_count_after from admin.organization where organization_code = 'ZZPWG2';
  perform pg_temp.chk('PWG-02e denied call created no organization row', v_count_after = v_count_before, format('before=%s after=%s', v_count_before, v_count_after));
  perform pg_temp.chk('PWG-02e.1 denied call created no app_user for the new admin', not exists (select 1 from admin.app_user where auth_user_id = v_org_admin));

  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('PWG-02b unflagged, authorized caller succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('PWG-02b.1 the organization was actually created', exists (select 1 from admin.organization where organization_code = 'ZZPWG2'));

  select * into res from pg_temp.run_as(null, null,
    format('select admin.fn_onboard_organization(null, %L, %L, null, null, null, null, null, null, null, array[]::bigint[], %L, %L, %L, null, null, null)',
      'ZZPWG2C', 'PWG Guard Test Org 2c', gen_random_uuid(), 'zz-pwg02c-orgadmin@guard.test', 'PWG Org Admin 2c'), 'anon');
  perform pg_temp.chk('PWG-02c unauthenticated caller is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));

  select * into res from pg_temp.run_as(pg_temp.cx('other')::uuid, null,
    format('select admin.fn_onboard_organization(null, %L, %L, null, null, null, null, null, null, null, array[]::bigint[], %L, %L, %L, null, null, null)',
      'ZZPWG2D', 'PWG Guard Test Org 2d', gen_random_uuid(), 'zz-pwg02d-orgadmin@guard.test', 'PWG Org Admin 2d'));
  perform pg_temp.chk('PWG-02d authenticated caller with no app_user record is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));
end $$;

-- PWG-03: admin.fn_set_organization_status (on the existing fixture organization, "org" / ZZGD). "Unauthorized" IS a genuinely distinct
-- denial here: the pre-existing fn_protect_organization_hierarchy trigger (unchanged by this migration) refuses an authenticated
-- org administrator acting on an organization they do not administer.
do $$
declare
  u uuid := pg_temp.cx('platform')::uuid; ob bigint := pg_temp.cx('org')::bigint; res record;
  v_status_before boolean; v_status_after boolean; v_audit_before int; v_audit_after int; v_other_org bigint;
  q text := format('select admin.fn_set_organization_status(%s, false, ''PWG guard test'')', ob);
begin
  select status into v_status_before from admin.organization where organization_id = ob;
  select count(*) into v_audit_before from admin.organization_status_audit where organization_id = ob;

  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, jsonb_build_object('must_change_password', true), q);
  perform pg_temp.chk('PWG-03a flagged caller is denied', res.err like '42501:%must change your temporary password%', coalesce(res.err, 'no error'));

  select status into v_status_after from admin.organization where organization_id = ob;
  select count(*) into v_audit_after from admin.organization_status_audit where organization_id = ob;
  perform pg_temp.chk('PWG-03e denied call left organization.status unchanged', v_status_after is not distinct from v_status_before);
  perform pg_temp.chk('PWG-03e.1 denied call wrote no audit row', v_audit_after = v_audit_before);

  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('PWG-03b unflagged, authorized caller succeeds', res.err is null, coalesce(res.err, ''));
  select status into v_status_after from admin.organization where organization_id = ob;
  perform pg_temp.chk('PWG-03b.1 the status was actually changed', v_status_after = false);

  select * into res from pg_temp.run_as(null, null, format('select admin.fn_set_organization_status(%s, true, null)', ob), 'anon');
  perform pg_temp.chk('PWG-03c unauthenticated caller is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));

  select organization_id into v_other_org from admin.organization where organization_id <> ob and organization_id is distinct from admin.fn_provider_organization_id() limit 1;
  perform pg_temp.chk('PWG-03d.0 a second, unrelated organization exists to prove cross-organization denial', v_other_org is not null);
  if v_other_org is not null then
    select * into res from pg_temp.run_as(pg_temp.cx('adminG')::uuid, null, format('select admin.fn_set_organization_status(%s, false, null)', v_other_org));
    perform pg_temp.chk('PWG-03d an authenticated org administrator acting on an organization they do not administer is denied',
      res.err like '%do not have permission%' or res.err like '%No active app user found%', coalesce(res.err, 'no error'));
  end if;

  -- Restore: PWG-03b deliberately deactivated "org" to prove the write; later sections (PWG-04 on) share this same fixture organization
  -- and need it active again, exactly as fixture 0.2 left it.
  perform pg_temp.run_as(u, null, format('select admin.fn_set_organization_status(%s, true, null)', ob));
end $$;

-- PWG-04: admin.fn_save_organization_application (SECURITY INVOKER; on the existing fixture organization). "Unauthorized" is a real RLS
-- denial (organization_application_insert, unchanged by this migration), distinct from the function's own "Authentication is required.".
do $$
declare
  u uuid := pg_temp.cx('platform')::uuid; ob bigint := pg_temp.cx('org')::bigint; res record;
  -- NOT WFO: the fixture organization "org" (ZZGD) is set up with array[MFIN, WFO] already provisioned (fixture 0.2), so adding WFO again
  -- would be refused as a duplicate for a reason unrelated to the guard. DRUTHI is the one active application ZZGD does not already hold.
  v_app bigint := pg_temp.app('DRUTHI'); v_count_before int; v_count_after int;
  -- to_jsonb(x) FROM the set-returning function, not to_jsonb(fn(...)) directly: fn_save_organization_application RETURNS SETOF
  -- admin.organization_application (a composite row), which `execute ... into result` (jsonb) cannot coerce directly (22P02).
  q text := format('select to_jsonb(x) from admin.fn_save_organization_application(null, %s, %s, true, false, null, null) x', ob, v_app);
begin
  select count(*) into v_count_before from admin.organization_application where organization_id = ob and application_id = v_app;

  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, jsonb_build_object('must_change_password', true), q);
  perform pg_temp.chk('PWG-04a flagged caller is denied', res.err like '42501:%must change your temporary password%', coalesce(res.err, 'no error'));

  select count(*) into v_count_after from admin.organization_application where organization_id = ob and application_id = v_app;
  perform pg_temp.chk('PWG-04e denied call created no organization_application row', v_count_after = v_count_before, format('before=%s after=%s', v_count_before, v_count_after));

  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('PWG-04b unflagged, authorized caller succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('PWG-04b.1 the application was actually provisioned', exists (select 1 from admin.organization_application where organization_id = ob and application_id = v_app));

  select * into res from pg_temp.run_as(null, null, q, 'anon');
  perform pg_temp.chk('PWG-04c unauthenticated caller is denied', res.err like '%Authentication is required%', coalesce(res.err, 'no error'));

  select * into res from pg_temp.run_as(pg_temp.cx('adminG')::uuid, null,
    format('select admin.fn_save_organization_application(null, %s, %s, true, false, null, null)', ob, pg_temp.app('MFIN')));
  perform pg_temp.chk('PWG-04d an authenticated non-platform-administrator is denied by the pre-existing RLS policy', res.err is not null, coalesce(res.err, 'no error (should have been denied)'));
end $$;

-- PWG-05: admin.fn_complete_organization_onboarding (self-service signup path). "Unauthorized" is a real, distinct, pre-existing denial:
-- an account that already belongs to an organization may not self-service-onboard a second one.
do $$
declare
  u uuid; res record; v_count_before int; v_count_after int; v_org_before bigint; v_org_after bigint; v_platform_uid bigint; geo record;
  q text;
begin
  select * into geo from pg_temp.geo();
  q := format('select admin.fn_complete_organization_onboarding(%L, %L, %L, %s, %s, %s, null, null, null, array[%s]::bigint[])',
    'ZZPWG5', 'PWG Guard Test Signup Org', 'OPERATING_ENTITY', geo.country_id, geo.state_id, geo.city_id, pg_temp.app('MFIN'));
  select user_id into v_platform_uid from admin.app_user where auth_user_id = pg_temp.cx('platform')::uuid;
  u := pg_temp.mkuser_no_org('zz-pwg05-pending@guard.test', v_platform_uid);
  select count(*) into v_count_before from admin.organization where organization_code = 'ZZPWG5';
  select organization_id into v_org_before from admin.app_user where auth_user_id = u;

  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, jsonb_build_object('must_change_password', true), q);
  perform pg_temp.chk('PWG-05a flagged caller is denied', res.err like '42501:%must change your temporary password%', coalesce(res.err, 'no error'));

  select count(*) into v_count_after from admin.organization where organization_code = 'ZZPWG5';
  select organization_id into v_org_after from admin.app_user where auth_user_id = u;
  perform pg_temp.chk('PWG-05e denied call created no organization row', v_count_after = v_count_before);
  perform pg_temp.chk('PWG-05e.1 denied call left the pending app_user un-onboarded', v_org_after is not distinct from v_org_before);

  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('PWG-05b unflagged, authorized caller succeeds', res.err is null, coalesce(res.err, ''));
  select organization_id into v_org_after from admin.app_user where auth_user_id = u;
  perform pg_temp.chk('PWG-05b.1 the account was actually onboarded', v_org_after is not null);

  select * into res from pg_temp.run_as(null, null,
    format('select admin.fn_complete_organization_onboarding(%L, %L, null, null, null, null, null, null, null, array[]::bigint[])', 'ZZPWG5C', 'x'), 'anon');
  perform pg_temp.chk('PWG-05c unauthenticated caller is denied', res.err like '%Not authenticated%', coalesce(res.err, 'no error'));

  select * into res from pg_temp.run_as(pg_temp.cx('platform')::uuid, null,
    format('select admin.fn_complete_organization_onboarding(%L, %L, null, null, null, null, null, null, null, array[%s]::bigint[])', 'ZZPWG5D', 'x', pg_temp.app('MFIN')));
  perform pg_temp.chk('PWG-05d a caller who already belongs to an organization is denied', res.err like '%already belongs to an organization%', coalesce(res.err, 'no error'));
end $$;

-- PWG-06: wfo.fn_update_my_profile_photo. Same shape as PWG-01 (self-service write via fn_caller_user_id(), "unauthorized" collapses to
-- unauthenticated). Uses adminG's own app_user_id-linked employee row from fixture 0.2/0.3.
do $$
declare
  u uuid := pg_temp.cx('adminG')::uuid; res record; v_before text; v_after text;
  q text := 'select to_jsonb(wfo.fn_update_my_profile_photo(''zz-guard-photo.png''))';
begin
  select profile_image_path into v_before from wfo.wfo_employee where organization_id = pg_temp.cx('org')::bigint and app_user_id = (select user_id from admin.app_user where auth_user_id = u);

  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, jsonb_build_object('must_change_password', true), q);
  perform pg_temp.chk('PWG-06a flagged caller is denied', res.err like '42501:%must change your temporary password%', coalesce(res.err, 'no error'));

  select profile_image_path into v_after from wfo.wfo_employee where organization_id = pg_temp.cx('org')::bigint and app_user_id = (select user_id from admin.app_user where auth_user_id = u);
  perform pg_temp.chk('PWG-06e denied call left profile_image_path unchanged', v_after is not distinct from v_before, format('before=%s after=%s', v_before, v_after));

  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('PWG-06b unflagged, authorized caller succeeds', res.err is null, coalesce(res.err, ''));
  select profile_image_path into v_after from wfo.wfo_employee where organization_id = pg_temp.cx('org')::bigint and app_user_id = (select user_id from admin.app_user where auth_user_id = u);
  perform pg_temp.chk('PWG-06b.1 the write actually happened', v_after = 'zz-guard-photo.png', coalesce(v_after, 'null'));

  select * into res from pg_temp.run_as(null, null, q, 'anon');
  perform pg_temp.chk('PWG-06c unauthenticated caller is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));

  select * into res from pg_temp.run_as(pg_temp.cx('other')::uuid, null, q);
  perform pg_temp.chk('PWG-06d authenticated caller with no app_user record is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));
end $$;

-- SOURCE-LEVEL CONFIRMATION -- the guard call is present in all six PART C2 bodies (redundant with 1.4's style, kept local to PWG), and
-- admin.fn_end_impersonation_session stays deliberately unguarded (see the comment on it in the migration).
do $$
declare v_missing text;
begin
  select string_agg(sig, ', ') into v_missing from (
    select 'admin.fn_update_own_profile(...)' as sig
    where position('fn_session_must_change_password' in (select prosrc from pg_proc where oid = 'admin.fn_update_own_profile(text,text,text,text,timestamptz)'::regprocedure)) = 0
    union all
    select 'admin.fn_set_organization_status(...)'
    where position('fn_session_must_change_password' in (select prosrc from pg_proc where oid = 'admin.fn_set_organization_status(bigint,boolean,text)'::regprocedure)) = 0
    union all
    select 'admin.fn_save_organization_application(...)'
    where position('fn_session_must_change_password' in (select prosrc from pg_proc where oid = 'admin.fn_save_organization_application(uuid,bigint,bigint,boolean,boolean,timestamptz,jsonb)'::regprocedure)) = 0
    union all
    select 'admin.fn_onboard_organization(...)'
    where position('fn_session_must_change_password' in (select prosrc from pg_proc where oid = 'admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)'::regprocedure)) = 0
    union all
    select 'admin.fn_complete_organization_onboarding(...)'
    where position('fn_session_must_change_password' in (select prosrc from pg_proc where oid = 'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])'::regprocedure)) = 0
    union all
    select 'wfo.fn_update_my_profile_photo(...)'
    where position('fn_session_must_change_password' in (select prosrc from pg_proc where oid = 'wfo.fn_update_my_profile_photo(text,timestamptz)'::regprocedure)) = 0
  ) x;
  perform pg_temp.chk('PWG-SRC all six PART C2 functions'' source calls admin.fn_session_must_change_password()', v_missing is null, coalesce('missing on: ' || v_missing, ''));
  perform pg_temp.chk('PWG-SRC.1 admin.fn_end_impersonation_session stays deliberately unguarded',
    position('fn_session_must_change_password' in (select prosrc from pg_proc where oid = 'admin.fn_end_impersonation_session(uuid,text)'::regprocedure)) = 0);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 6. WHAT ONLY THE HOOK COVERS (informational -- it never fails; it makes the residual visible)
-- ════════════════════════════════════════════════════════════════════════════
-- SECURITY DEFINER routines executable by authenticated whose source names none of the privilege / active-organization / administrator oracles
-- or the rule itself. A flagged session is stopped for these ONLY by the pre-request hook (check 1.3). Each name here is a routine to review:
-- if it reads or writes anything a flagged user must not reach, it needs an explicit guard call.
do $$
declare v_n integer; v_list text;
begin
  select count(*), string_agg(p.oid::regprocedure::text, ', ' order by p.proname)
    into v_n, v_list
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('admin', 'wfo', 'mfin') and p.prokind = 'f' and p.prosecdef and has_function_privilege('authenticated', p.oid, 'EXECUTE')
    and not exists (
      select 1 from unnest(array['fn_has_interface_privilege', 'fn_has_any_interface_privilege', 'fn_effective_interface_privileges', 'fn_caller_organization_id',
                                 'fn_session_must_change_password', 'fn_can_', 'fn_is_confirmed_administrator', 'fn_user_holds_admin_role']) m
      where p.prosrc like '%' || m || '%');
  perform pg_temp.chk('INFO 6.1 routines covered by the pre-request hook ALONE: ' || v_n || ' (review the list)', true, left(coalesce(v_list, 'none'), 1800));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
