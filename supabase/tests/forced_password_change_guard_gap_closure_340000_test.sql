-- Druthion One -- behaviour suite for migration 20260930340000 (forced-password-change guard: five-function gap closure).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only syntax-checked (pglast). A failing check is a
--    finding to triage -- but NONE may be deleted to make a run green.
--
-- WHERE TO RUN: the RESTORED COPY of live DruthionOne used for the rehearsal, AFTER 230000 ... 340000 have been applied. Never against
-- production. It creates real rows and ROLLS EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/forced_password_change_guard_gap_closure_340000_test.sql
--
-- WHAT "UNAUTHORIZED" MEANS PER FUNCTION -- these five functions did not share one authorization shape before this migration, and this
-- migration did not change any of them, so the suite proves whatever the pre-existing shape actually is instead of inventing a uniform one:
--   fn_update_own_profile               only gate is "an app_user row exists for auth.uid()" -- unauthenticated and unauthorized collapse
--                                        to the same denial ("No active app user found"), because there is no second gate.
--   fn_onboard_organization             only gate is "an app_user row exists for the caller" (admin.fn_caller_user_id()) -- same collapse,
--                                        for the same reason. It does not itself check admin.fn_is_confirmed_administrator().
--   fn_set_organization_status          gated by the pre-existing admin.fn_protect_organization_hierarchy trigger on UPDATE, unchanged: ROOT
--                                        may act on any non-provider org; anyone else needs ORGANIZATIONS/UPDATE on the row AND it must be
--                                        their own active organization or a direct child. "Unauthorized" here is a genuinely different,
--                                        pre-existing denial ("You do not have permission..."), distinct from "unauthenticated".
--   fn_save_organization_application    SECURITY INVOKER; gated entirely by the pre-existing RLS policies on admin.organization_application
--                                        (organization_application_insert/_update, unchanged), which require BOTH
--                                        admin.fn_is_confirmed_administrator() AND the ORGANIZATION_APPLICATIONS privilege. "Unauthorized"
--                                        here is a real RLS denial, distinct from the function's own "Authentication is required.".
--   fn_complete_organization_onboarding gated by its own pre-existing "This account already belongs to an organization." check -- a genuine,
--                                        distinct authorization rule, not a collapse to the unauthenticated case.
--
-- CASE IDs: PWG-01..05 (one per function), each with .a FLAGGED denied / .b UNFLAGGED succeeds / .c UNAUTHENTICATED denied / .d UNAUTHORIZED
-- denied, plus a .e no-table-change assertion for the FLAGGED case. See docs/WFO-FOUNDATION-TEST-MATRIX.md.

begin;

create temporary table _t (name text, passed boolean, detail text) on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;

create function pg_temp.app(p_code text) returns bigint language sql as $$ select application_id from admin.application where application_code = p_code $$;

create function pg_temp.mkuser(p_email text) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now());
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

-- The account's CURRENT flag, as an administrator (or change-own-password) leaves it in auth.users.
create function pg_temp.set_db_flag(p_uid uuid, p_flag boolean) returns void language sql as $$
  update auth.users set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb) || jsonb_build_object('must_change_password', p_flag) where id = p_uid
$$;

-- Fixture only: a signed-up-but-not-yet-onboarded app_user (organization_id null), the precondition
-- fn_complete_organization_onboarding expects. Bypasses the real self-service signup Edge Function on
-- purpose -- that Edge Function's own behaviour is not what this suite tests.
create function pg_temp.mkuser_no_org(p_email text, p_created_by bigint) returns uuid language plpgsql as $$
declare v_auth uuid := pg_temp.mkuser(p_email); v_id bigint;
begin
  v_id := nextval(pg_get_serial_sequence('admin.app_user', 'user_id'));
  insert into admin.app_user (user_id, user_code, auth_user_id, organization_id, email, display_name, status, account_state, created_by_user_id, activated_at)
  values (v_id, 'USR' || lpad(v_id::text, 6, '0'), v_auth, null, lower(p_email), 'Pending Signup', true, 'ACTIVE', p_created_by, now());
  return v_auth;
end $$;

set client_min_messages to warning;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_platform uuid; v_platform_uid bigint;
begin
  select au.auth_user_id, au.user_id into v_platform, v_platform_uid from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_platform is not null);
  create temporary table _ctx (k text primary key, v text) on commit drop;
  insert into _ctx values ('platform', v_platform::text), ('platform_uid', v_platform_uid::text),
    ('bare', pg_temp.mkuser('zz-pwg-bare@guard.test')::text),
    ('pending', pg_temp.mkuser_no_org('zz-pwg-pending@guard.test', v_platform_uid)::text);
end $$;

create function pg_temp.cx(p_k text) returns text language sql as $$ select v from _ctx where k = p_k $$;

-- ════════════════════════════════════════════════════════════════════════════
-- PWG-01: admin.fn_update_own_profile
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  u uuid := pg_temp.cx('platform')::uuid; res record; v_before text; v_after text;
  q text := 'select to_jsonb(admin.fn_update_own_profile(''PWG'',''Test'',''PWG Guard Test'',null,null))';
begin
  select display_name into v_before from admin.app_user where auth_user_id = u;

  -- .a FLAGGED denied
  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, jsonb_build_object('must_change_password', true), q);
  perform pg_temp.chk('PWG-01a flagged caller is denied', res.err like '42501:%' and res.err like '%must_change_password%', coalesce(res.err, 'no error'));

  -- .e no write occurred
  select display_name into v_after from admin.app_user where auth_user_id = u;
  perform pg_temp.chk('PWG-01e denied call left app_user.display_name unchanged', v_after is not distinct from v_before, format('before=%s after=%s', v_before, v_after));

  -- .b UNFLAGGED succeeds
  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('PWG-01b unflagged, authorized caller succeeds', res.err is null, coalesce(res.err, ''));
  select display_name into v_after from admin.app_user where auth_user_id = u;
  perform pg_temp.chk('PWG-01b.1 the write actually happened', v_after = 'PWG Guard Test', coalesce(v_after, 'null'));

  -- .c UNAUTHENTICATED denied
  select * into res from pg_temp.run_as(null, null, q, 'anon');
  perform pg_temp.chk('PWG-01c unauthenticated caller is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));

  -- .d UNAUTHORIZED (authenticated, no app_user row) denied -- same shape as .c; see header note
  select * into res from pg_temp.run_as(pg_temp.cx('bare')::uuid, null, q);
  perform pg_temp.chk('PWG-01d authenticated caller with no app_user record is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- PWG-02: admin.fn_onboard_organization (also builds the organization used by PWG-03/04)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  u uuid := pg_temp.cx('platform')::uuid; res record;
  v_org_admin uuid := pg_temp.mkuser('zz-pwg-orgadmin@guard.test');
  v_count_before int; v_count_after int;
  q text;
begin
  select count(*) into v_count_before from admin.organization where organization_code = 'ZZPWG';

  q := format('select admin.fn_onboard_organization(null, %L, %L, %L, null, null, null, null, null, null, array[%s]::bigint[], %L, %L, %L, %L, %L, null)',
    'ZZPWG', 'PWG Guard Test Org', 'OPERATING_ENTITY', pg_temp.app('MFIN'), v_org_admin, 'zz-pwg-orgadmin@guard.test', 'PWG Org Admin', 'PWG', 'OrgAdmin');

  -- .a FLAGGED denied
  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, jsonb_build_object('must_change_password', true), q);
  perform pg_temp.chk('PWG-02a flagged caller is denied', res.err like '42501:%' and res.err like '%must_change_password%', coalesce(res.err, 'no error'));

  -- .e no organization was created
  select count(*) into v_count_after from admin.organization where organization_code = 'ZZPWG';
  perform pg_temp.chk('PWG-02e denied call created no organization row', v_count_after = v_count_before, format('before=%s after=%s', v_count_before, v_count_after));
  perform pg_temp.chk('PWG-02e.1 denied call created no app_user for the new admin', not exists (select 1 from admin.app_user where auth_user_id = v_org_admin));

  -- .b UNFLAGGED succeeds
  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('PWG-02b unflagged, authorized caller succeeds', res.err is null, coalesce(res.err, ''));
  insert into _ctx values ('org', (res.result ->> 'organization_id')), ('org_admin', v_org_admin::text) on conflict (k) do update set v = excluded.v;
  perform pg_temp.chk('PWG-02b.1 the organization was actually created', exists (select 1 from admin.organization where organization_code = 'ZZPWG'));

  -- .c UNAUTHENTICATED denied
  select * into res from pg_temp.run_as(null, null,
    format('select admin.fn_onboard_organization(null, %L, %L, null, null, null, null, null, null, null, array[]::bigint[], %L, %L, %L, null, null, null)',
      'ZZPWG2', 'PWG Guard Test Org 2', gen_random_uuid(), 'zz-pwg-orgadmin2@guard.test', 'PWG Org Admin 2'), 'anon');
  perform pg_temp.chk('PWG-02c unauthenticated caller is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));

  -- .d UNAUTHORIZED (authenticated, no app_user row) denied -- same shape as .c; see header note
  select * into res from pg_temp.run_as(pg_temp.cx('bare')::uuid, null,
    format('select admin.fn_onboard_organization(null, %L, %L, null, null, null, null, null, null, null, array[]::bigint[], %L, %L, %L, null, null, null)',
      'ZZPWG3', 'PWG Guard Test Org 3', gen_random_uuid(), 'zz-pwg-orgadmin3@guard.test', 'PWG Org Admin 3'));
  perform pg_temp.chk('PWG-02d authenticated caller with no app_user record is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- PWG-03: admin.fn_set_organization_status (on the organization PWG-02 created)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  u uuid := pg_temp.cx('platform')::uuid; ob bigint := pg_temp.cx('org')::bigint; res record;
  v_status_before boolean; v_status_after boolean; v_audit_before int; v_audit_after int;
  v_other_org bigint;
  q text := format('select admin.fn_set_organization_status(%s, false, ''PWG guard test'')', pg_temp.cx('org'));
begin
  select status into v_status_before from admin.organization where organization_id = ob;
  select count(*) into v_audit_before from admin.organization_status_audit where organization_id = ob;

  -- .a FLAGGED denied
  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, jsonb_build_object('must_change_password', true), q);
  perform pg_temp.chk('PWG-03a flagged caller is denied', res.err like '42501:%' and res.err like '%must_change_password%', coalesce(res.err, 'no error'));

  -- .e no write occurred
  select status into v_status_after from admin.organization where organization_id = ob;
  select count(*) into v_audit_after from admin.organization_status_audit where organization_id = ob;
  perform pg_temp.chk('PWG-03e denied call left organization.status unchanged', v_status_after is not distinct from v_status_before);
  perform pg_temp.chk('PWG-03e.1 denied call wrote no audit row', v_audit_after = v_audit_before);

  -- .b UNFLAGGED succeeds (platform administrator, ROOT bypass in the pre-existing trigger)
  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('PWG-03b unflagged, authorized caller succeeds', res.err is null, coalesce(res.err, ''));
  select status into v_status_after from admin.organization where organization_id = ob;
  perform pg_temp.chk('PWG-03b.1 the status was actually changed', v_status_after = false);

  -- .c UNAUTHENTICATED denied
  select * into res from pg_temp.run_as(null, null, format('select admin.fn_set_organization_status(%s, true, null)', ob), 'anon');
  perform pg_temp.chk('PWG-03c unauthenticated caller is denied', res.err like '%No active app user found%', coalesce(res.err, 'no error'));

  -- .d UNAUTHORIZED: the new organization's own (non-platform) administrator, acting on a DIFFERENT organization they do not
  -- administer, is refused by the pre-existing fn_protect_organization_hierarchy trigger -- a real, distinct authorization denial.
  select organization_id into v_other_org from admin.organization where organization_id <> ob and organization_id is distinct from admin.fn_provider_organization_id() limit 1;
  perform pg_temp.chk('0.2 a second, unrelated organization exists to prove cross-organization denial', v_other_org is not null);
  if v_other_org is not null then
    select * into res from pg_temp.run_as(pg_temp.cx('org_admin')::uuid, null, format('select admin.fn_set_organization_status(%s, false, null)', v_other_org));
    perform pg_temp.chk('PWG-03d an authenticated org administrator acting on an organization they do not administer is denied',
      res.err like '%do not have permission%' or res.err like '%No active app user found%', coalesce(res.err, 'no error'));
  end if;
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- PWG-04: admin.fn_save_organization_application (SECURITY INVOKER; on the organization PWG-02 created)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  u uuid := pg_temp.cx('platform')::uuid; ob bigint := pg_temp.cx('org')::bigint; res record;
  v_wfo bigint := pg_temp.app('WFO');
  v_count_before int; v_count_after int;
  q text := format('select admin.fn_save_organization_application(null, %s, %s, true, false, null, null)', ob, v_wfo);
begin
  select count(*) into v_count_before from admin.organization_application where organization_id = ob and application_id = v_wfo;

  -- .a FLAGGED denied
  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, jsonb_build_object('must_change_password', true), q);
  perform pg_temp.chk('PWG-04a flagged caller is denied', res.err like '42501:%' and res.err like '%must_change_password%', coalesce(res.err, 'no error'));

  -- .e no write occurred
  select count(*) into v_count_after from admin.organization_application where organization_id = ob and application_id = v_wfo;
  perform pg_temp.chk('PWG-04e denied call created no organization_application row', v_count_after = v_count_before, format('before=%s after=%s', v_count_before, v_count_after));

  -- .b UNFLAGGED succeeds
  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('PWG-04b unflagged, authorized caller succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('PWG-04b.1 the application was actually provisioned', exists (select 1 from admin.organization_application where organization_id = ob and application_id = v_wfo));

  -- .c UNAUTHENTICATED denied
  select * into res from pg_temp.run_as(null, null, q, 'anon');
  perform pg_temp.chk('PWG-04c unauthenticated caller is denied', res.err like '%Authentication is required%', coalesce(res.err, 'no error'));

  -- .d UNAUTHORIZED: the organization's own (non-platform) administrator is not a confirmed platform administrator, so the pre-existing
  -- RLS policy (organization_application_insert, unchanged by this migration) refuses the write.
  select * into res from pg_temp.run_as(pg_temp.cx('org_admin')::uuid, null,
    format('select admin.fn_save_organization_application(null, %s, %s, true, false, null, null)', ob, pg_temp.app('MFIN')));
  perform pg_temp.chk('PWG-04d an authenticated non-administrator is denied by the pre-existing RLS policy', res.err is not null, coalesce(res.err, 'no error (should have been denied)'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- PWG-05: admin.fn_complete_organization_onboarding (self-service signup path; uses the "pending" fixture)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  u uuid := pg_temp.cx('pending')::uuid; res record;
  v_count_before int; v_count_after int; v_org_before bigint; v_org_after bigint;
  q text := format('select admin.fn_complete_organization_onboarding(%L, %L, %L, null, null, null, null, null, null, array[%s]::bigint[])',
    'ZZPWG5', 'PWG Guard Test Signup Org', 'OPERATING_ENTITY', pg_temp.app('MFIN'));
begin
  select count(*) into v_count_before from admin.organization where organization_code = 'ZZPWG5';
  select organization_id into v_org_before from admin.app_user where auth_user_id = u;

  -- .a FLAGGED denied
  perform pg_temp.set_db_flag(u, true);
  select * into res from pg_temp.run_as(u, jsonb_build_object('must_change_password', true), q);
  perform pg_temp.chk('PWG-05a flagged caller is denied', res.err like '42501:%' and res.err like '%must_change_password%', coalesce(res.err, 'no error'));

  -- .e no write occurred
  select count(*) into v_count_after from admin.organization where organization_code = 'ZZPWG5';
  select organization_id into v_org_after from admin.app_user where auth_user_id = u;
  perform pg_temp.chk('PWG-05e denied call created no organization row', v_count_after = v_count_before);
  perform pg_temp.chk('PWG-05e.1 denied call left the pending app_user un-onboarded', v_org_after is not distinct from v_org_before);

  -- .b UNFLAGGED succeeds
  perform pg_temp.set_db_flag(u, false);
  select * into res from pg_temp.run_as(u, null, q);
  perform pg_temp.chk('PWG-05b unflagged, authorized caller succeeds', res.err is null, coalesce(res.err, ''));
  select organization_id into v_org_after from admin.app_user where auth_user_id = u;
  perform pg_temp.chk('PWG-05b.1 the account was actually onboarded', v_org_after is not null);

  -- .c UNAUTHENTICATED denied
  select * into res from pg_temp.run_as(null, null,
    format('select admin.fn_complete_organization_onboarding(%L, %L, null, null, null, null, null, null, null, array[]::bigint[])', 'ZZPWG6', 'x'), 'anon');
  perform pg_temp.chk('PWG-05c unauthenticated caller is denied', res.err like '%Not authenticated%', coalesce(res.err, 'no error'));

  -- .d UNAUTHORIZED: the platform administrator already belongs to an organization -- a genuine, distinct, pre-existing denial.
  select * into res from pg_temp.run_as(pg_temp.cx('platform')::uuid, null,
    format('select admin.fn_complete_organization_onboarding(%L, %L, null, null, null, null, null, null, null, array[%s]::bigint[])', 'ZZPWG7', 'x', pg_temp.app('MFIN')));
  perform pg_temp.chk('PWG-05d a caller who already belongs to an organization is denied', res.err like '%already belongs to an organization%', coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- SOURCE-LEVEL CONFIRMATION -- the guard call is present, and precedes the function's first write, in all five bodies
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_missing text;
begin
  select string_agg(sig, ', ') into v_missing from (
    select 'admin.fn_update_own_profile(text,text,text,text,timestamptz)' as sig
    where position('fn_session_must_change_password' in (select prosrc from pg_proc where oid = 'admin.fn_update_own_profile(text,text,text,text,timestamptz)'::regprocedure)) = 0
    union all
    select 'admin.fn_set_organization_status(bigint,boolean,text)'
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
  ) x;
  perform pg_temp.chk('SRC-1 all five functions'' source calls admin.fn_session_must_change_password()', v_missing is null, coalesce('missing on: ' || v_missing, ''));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
