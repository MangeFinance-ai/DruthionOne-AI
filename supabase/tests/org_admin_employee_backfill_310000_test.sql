-- Druthion One -- behaviour suite for migration 20260930310000 (administrator -> employee backfill).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only syntax-checked (pglast). Steps marked "REHEARSAL:" are
--    guesses the first run will confirm or correct. A failing check is a finding to triage -- but NONE may be deleted to make a run green.
--
-- WHERE TO RUN: the RESTORED COPY of live DruthionOne used for the rehearsal, AFTER 230000 ... 310000 have been applied. Never against production.
-- It creates real rows (organizations, auth.users, memberships, roles, employees) and ROLLS EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/org_admin_employee_backfill_310000_test.sql      (through the reh() guard)
--
-- THE SCENARIO. The migration has already run once against the copy (it created the System Administrator's employee, if that account qualified). This suite
-- builds a set of ADMINISTRATORS WITHOUT EMPLOYEES -- by creating each organization the supported way and then removing the employee the setup made, which
-- is exactly the shape of an administrator created before employees existed -- and runs the function on them: the eligible ones get one employee, every
-- ineligible one is reported with its reason, an existing or possibly-existing record is preserved, and a second run changes nothing.
--
-- CASE IDs: BF-01..BF-12 (defined in docs/WFO-FOUNDATION-TEST-MATRIX.md, section "Organization administrator backfill").

begin;

create temporary table _t   (name text, passed boolean, detail text) on commit drop;
create temporary table _ctx (k text primary key, v text)            on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;
create function pg_temp.cx(p_k text) returns text language sql as $$ select v from _ctx where k = p_k $$;
create function pg_temp.app(p_code text) returns bigint language sql as $$ select application_id from admin.application where application_code = p_code $$;

-- An Auth user stamped exactly as the provision-employee / onboard-organization Edge Functions stamp the account they mint.
create function pg_temp.mkuser(p_email text, p_caller uuid default null) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_app_meta_data)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now(),
          case when p_caller is null then '{}'::jsonb
               else jsonb_build_object('must_change_password', true, 'provisioning',
                      jsonb_build_object('purpose', 'employee-login', 'caller', p_caller::text, 'request_id', 'req-' || lower(p_email), 'created_at', now())) end);
  return v;
end $$;

create function pg_temp.run(p_uid uuid, p_sql text, out result jsonb, out err text) language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  execute p_sql into result;
  perform set_config('role', 'none', true);
exception when others then
  perform set_config('role', 'none', true);
  err := sqlstate || ': ' || sqlerrm;
end $$;

create function pg_temp.setup_payload(p_code text, p_apps bigint[], p_admin uuid, p_email text) returns jsonb language sql as $$
  select jsonb_build_object(
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'Backfill Test ' || p_code,
                                       'type', 'OPERATING_ENTITY', 'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
    'application_ids', to_jsonb(p_apps),
    'admin', jsonb_build_object('auth_user_id', p_admin, 'login_email', p_email, 'invitation_email', p_email, 'request_id', 'req-' || lower(p_email),
                                'display_name', 'Admin ' || p_code, 'first_name', 'Admin', 'last_name', p_code,
      'employee', jsonb_build_object('first_name', 'Admin', 'last_name', p_code, 'work_email', p_email, 'title', 'Organization Administrator',
                                     'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))
$$;

-- Identity table row counts, to prove the backfill writes nothing but employees and its own log.
create function pg_temp.identity_counts() returns text language sql as $$
  select concat_ws('/', (select count(*) from auth.users), (select count(*) from admin.app_user), (select count(*) from admin.user_organization), (select count(*) from admin.user_role))
$$;

-- One organization + its administrator, made the supported way; then the employee the setup created is REMOVED (an administrator that predates employees).
create function pg_temp.mkadmin_without_employee(p_key text, p_code text, p_apps bigint[], p_platform uuid, p_keep_employee boolean default false) returns void language plpgsql as $$
declare v_auth uuid; v_email text := 'zz-bf-' || lower(p_key) || '@backfill.test'; res record; v_org bigint;
begin
  v_auth := pg_temp.mkuser(v_email, p_platform);
  select * into res from pg_temp.run(p_platform, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload(p_code, p_apps, v_auth, v_email)));
  if res.err is not null then raise exception 'fixture % failed: %', p_key, res.err; end if;
  v_org := (res.result ->> 'organization_id')::bigint;
  insert into _ctx values ('auth_' || p_key, v_auth::text), ('org_' || p_key, v_org::text), ('email_' || p_key, v_email);
  if not p_keep_employee then
    delete from wfo.wfo_employee_job_history     where organization_id = v_org and employee_id in (select employee_id from wfo.wfo_employee where auth_user_id = v_auth and organization_id = v_org);
    delete from wfo.wfo_employee_manager_history where organization_id = v_org and employee_id in (select employee_id from wfo.wfo_employee where auth_user_id = v_auth and organization_id = v_org);
    delete from wfo.wfo_employee where auth_user_id = v_auth and organization_id = v_org;
  end if;
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_admin uuid; v_wfo bigint := pg_temp.app('WFO'); v_mfin bigint := pg_temp.app('MFIN'); v_prof bigint;
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  insert into _ctx values ('platform', v_admin::text);

  perform pg_temp.mkadmin_without_employee('a', 'ZZBFA', array[v_wfo, v_mfin], v_admin);            -- eligible
  perform pg_temp.mkadmin_without_employee('b', 'ZZBFB', array[v_mfin], v_admin);                    -- Workforce NOT provisioned
  perform pg_temp.mkadmin_without_employee('c', 'ZZBFC', array[v_wfo], v_admin, true);               -- already has an employee (kept)
  perform pg_temp.mkadmin_without_employee('d', 'ZZBFD', array[v_wfo], v_admin);                     -- has an UNLINKED employee that could be them
  perform pg_temp.mkadmin_without_employee('e', 'ZZBFE', array[v_wfo], v_admin);                     -- marked as a non-employee (technical account)
  perform pg_temp.mkadmin_without_employee('f', 'ZZBFF', array[v_wfo], v_admin);                     -- account not active (banned)
  perform pg_temp.mkadmin_without_employee('g', 'ZZBFG', array[v_wfo], v_admin);                     -- profile without a usable name
  perform pg_temp.chk('0.2 seven organizations and their administrators were set up', (select count(*) from _ctx where k like 'org\_%' escape '\') = 7);

  -- D: an UNLINKED employee record with the administrator's own e-mail (a hand-made record from before Auth links existed)
  insert into wfo.wfo_employee (organization_id, first_name, last_name, work_email, employment_type, employment_status, hire_date)
  values (pg_temp.cx('org_d')::bigint, 'Dee', 'Existing', pg_temp.cx('email_d'), 'employee', 'active', current_date);
  -- E: marked as a technical account. F: banned.
  update auth.users set raw_app_meta_data = raw_app_meta_data || jsonb_build_object('account_kind', 'service') where id = pg_temp.cx('auth_e')::uuid;
  update auth.users set banned_until = now() + interval '30 days' where id = pg_temp.cx('auth_f')::uuid;
  -- G: names removed from the legacy profile, so the required fields have to be derived from what is left (the display name) or defaulted.
  update admin.app_user set first_name = null, last_name = null, display_name = 'Solo' where auth_user_id = pg_temp.cx('auth_g')::uuid;

  -- DUAL: administrator of A (primary) is ALSO an ORG_ADMIN member of C, NOT primary -- an administrator of a second organization is not its employee.
  v_prof := admin.fn_legacy_user_id_for(pg_temp.cx('auth_a')::uuid);
  insert into admin.user_organization (user_id, auth_user_id, organization_id, is_primary, status) values (v_prof, pg_temp.cx('auth_a')::uuid, pg_temp.cx('org_c')::bigint, false, true) on conflict do nothing;
  perform admin.fn_assign_access(array[v_prof], array[pg_temp.cx('org_c')::bigint], (select role_id from admin.role where role_code = 'ORG_ADMIN' and organization_id is null));
  perform pg_temp.chk('0.3 fixtures: A, B, D, E, F, G administrators have NO employee; C has one; D has one unlinked record',
    not exists (select 1 from wfo.wfo_employee where auth_user_id in (pg_temp.cx('auth_a')::uuid, pg_temp.cx('auth_b')::uuid, pg_temp.cx('auth_d')::uuid, pg_temp.cx('auth_e')::uuid, pg_temp.cx('auth_f')::uuid, pg_temp.cx('auth_g')::uuid))
    and exists (select 1 from wfo.wfo_employee where auth_user_id = pg_temp.cx('auth_c')::uuid and organization_id = pg_temp.cx('org_c')::bigint)
    and (select count(*) from wfo.wfo_employee where organization_id = pg_temp.cx('org_d')::bigint and auth_user_id is null) = 1);
  insert into _ctx values ('c_emp', (select employee_id::text from wfo.wfo_employee where auth_user_id = pg_temp.cx('auth_c')::uuid and organization_id = pg_temp.cx('org_c')::bigint),
                           'c_updated', (select updated_at::text from wfo.wfo_employee where auth_user_id = pg_temp.cx('auth_c')::uuid and organization_id = pg_temp.cx('org_c')::bigint));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. CATALOG AND ACCESS -- BF-01
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare res record;
begin
  perform pg_temp.chk('BF-01a the function and the log table exist',
    to_regprocedure('wfo.fn_backfill_organization_administrators(boolean)') is not null and to_regclass('wfo.wfo_employee_backfill_log') is not null);
  perform pg_temp.chk('BF-01b the function is postgres-only: not executable by PUBLIC, anon, authenticated or service_role',
    not has_function_privilege('anon', 'wfo.fn_backfill_organization_administrators(boolean)', 'EXECUTE') and not has_function_privilege('authenticated', 'wfo.fn_backfill_organization_administrators(boolean)', 'EXECUTE')
    and not has_function_privilege('service_role', 'wfo.fn_backfill_organization_administrators(boolean)', 'EXECUTE') and not has_function_privilege('public', 'wfo.fn_backfill_organization_administrators(boolean)', 'EXECUTE'));
  perform pg_temp.chk('BF-01c the log table has row security ON, both standing restrictive policies, and no grant to any request role',
    (select relrowsecurity from pg_class where oid = 'wfo.wfo_employee_backfill_log'::regclass)
    and (select count(*) from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_backfill_log' and permissive = 'RESTRICTIVE' and policyname in ('must_change_password_guard', 'active_organization_only')) = 2
    and not exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_backfill_log' and permissive = 'PERMISSIVE')
    and not has_table_privilege('authenticated', 'wfo.wfo_employee_backfill_log', 'SELECT') and not has_table_privilege('anon', 'wfo.wfo_employee_backfill_log', 'SELECT'));
  select * into res from pg_temp.run(pg_temp.cx('platform')::uuid, 'select to_jsonb(count(*)) from wfo.fn_backfill_organization_administrators(true)');
  perform pg_temp.chk('BF-01d even a PLATFORM ADMINISTRATOR signed in through the API cannot run it (permission denied)', res.err like '42501%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(pg_temp.cx('platform')::uuid, 'select to_jsonb(count(*)) from wfo.wfo_employee_backfill_log');
  perform pg_temp.chk('BF-01e ...nor read the log', res.err like '42501%', coalesce(res.err, 'no error'));
  perform pg_temp.chk('BF-01f the function takes ONE argument, a boolean: no organization, user, employee or role can be passed in',
    (select pronargs from pg_proc where oid = 'wfo.fn_backfill_organization_administrators(boolean)'::regprocedure) = 1);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. THE DRY RUN WRITES NOTHING -- BF-02
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_emp bigint := (select count(*) from wfo.wfo_employee); v_log bigint := (select count(*) from wfo.wfo_employee_backfill_log); v_id text := pg_temp.identity_counts(); r record;
begin
  create temporary table _dry on commit drop as select * from wfo.fn_backfill_organization_administrators(true);
  perform pg_temp.chk('BF-02a a dry run reports A and G as would_create', (select count(*) from _dry where outcome = 'would_create' and organization_id in (pg_temp.cx('org_a')::bigint, pg_temp.cx('org_g')::bigint)) = 2);
  perform pg_temp.chk('BF-02b ...and writes NOTHING: no employee, no log row, no identity row',
    (select count(*) from wfo.wfo_employee) = v_emp and (select count(*) from wfo.wfo_employee_backfill_log) = v_log and pg_temp.identity_counts() = v_id);
  perform pg_temp.chk('BF-02c the report carries the SOURCE of every derived field, and the roles that made the login an administrator',
    (select derived ?& array['roles', 'first_name', 'last_name', 'work_email', 'work_phone', 'title', 'hire_date', 'employment_type', 'employment_status', 'not_derived'] from _dry where organization_id = pg_temp.cx('org_a')::bigint and auth_user_id = pg_temp.cx('auth_a')::uuid));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. THE REAL RUN -- BF-03 .. BF-08
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_id text := pg_temp.identity_counts(); v_c_emp uuid := pg_temp.cx('c_emp')::uuid;
        oa bigint := pg_temp.cx('org_a')::bigint; ob bigint := pg_temp.cx('org_b')::bigint; oc bigint := pg_temp.cx('org_c')::bigint; od bigint := pg_temp.cx('org_d')::bigint;
        oe bigint := pg_temp.cx('org_e')::bigint; ofx bigint := pg_temp.cx('org_f')::bigint; og bigint := pg_temp.cx('org_g')::bigint;
        aa uuid := pg_temp.cx('auth_a')::uuid; ag uuid := pg_temp.cx('auth_g')::uuid;
begin
  create temporary table _run1 on commit drop as select * from wfo.fn_backfill_organization_administrators(false);

  -- BF-03: the eligible administrator
  perform pg_temp.chk('BF-03a A: ONE employee was created, in A, linked by the AUTH UUID, with a system-generated number',
    (select count(*) from wfo.wfo_employee e where e.auth_user_id = aa and e.organization_id = oa and e.employee_number ~ '^EMP-[0-9]{6,}$') = 1
    and exists (select 1 from _run1 where auth_user_id = aa and organization_id = oa and outcome = 'created'));
  perform pg_temp.chk('BF-03b ...active, an employee, titled from the role, with a work e-mail (the profile''s, else the login e-mail)',
    exists (select 1 from wfo.wfo_employee e where e.auth_user_id = aa and e.organization_id = oa and e.employment_status = 'active' and e.employment_type = 'employee'
              and e.title = 'Organization Administrator' and lower(e.work_email) = lower(pg_temp.cx('email_a'))));
  perform pg_temp.chk('BF-03c ...its hire date is a PROXY (the profile creation date, never in the future), recorded as such in the report',
    exists (select 1 from wfo.wfo_employee e where e.auth_user_id = aa and e.organization_id = oa and e.hire_date <= current_date)
    and (select derived ->> 'hire_date' from _run1 where auth_user_id = aa and organization_id = oa) like 'PROXY:%');
  perform pg_temp.chk('BF-03d ...and the log records it: roles, sources, and needs_review = false because no REQUIRED field had to be defaulted',
    exists (select 1 from wfo.wfo_employee_backfill_log l where l.auth_user_id = aa and l.organization_id = oa and not l.needs_review and l.roles @> array['ORG_ADMIN'] and l.derived ? 'hire_date'));

  -- BF-04: a profile that cannot supply a name
  perform pg_temp.chk('BF-04a G: the required names are derived from the display name and DEFAULTED for the rest -- first "Solo", last "(not recorded)"',
    exists (select 1 from wfo.wfo_employee e where e.auth_user_id = ag and e.organization_id = og and e.first_name = 'Solo' and e.last_name = '(not recorded)'));
  perform pg_temp.chk('BF-04b ...and the row is FLAGGED needs_review, with the default named in the report',
    exists (select 1 from _run1 where auth_user_id = ag and needs_review and derived ->> 'last_name' = 'DEFAULT:not_recorded')
    and exists (select 1 from wfo.wfo_employee_backfill_log where auth_user_id = ag and needs_review));

  -- BF-05: preserved, never duplicated
  perform pg_temp.chk('BF-05a C: the existing employee is PRESERVED -- same id, not updated -- and reported has_employee',
    exists (select 1 from wfo.wfo_employee e where e.employee_id = v_c_emp and e.updated_at = pg_temp.cx('c_updated')::timestamptz)
    and exists (select 1 from _run1 where organization_id = oc and auth_user_id = pg_temp.cx('auth_c')::uuid and outcome = 'has_employee'));
  perform pg_temp.chk('BF-05b C: still exactly one employee for that login there', (select count(*) from wfo.wfo_employee where auth_user_id = pg_temp.cx('auth_c')::uuid and organization_id = oc) = 1);
  perform pg_temp.chk('BF-05c D: an UNLINKED record that could be the same person is REPORTED (needs_review) and nothing is created or changed',
    exists (select 1 from _run1 where organization_id = od and outcome = 'needs_review' and reason like 'possible_existing_employee%')
    and (select count(*) from wfo.wfo_employee where organization_id = od) = 1
    and not exists (select 1 from wfo.wfo_employee where organization_id = od and auth_user_id is not null));

  -- BF-06: not eligible, with reasons
  perform pg_temp.chk('BF-06a B: Workforce is not provisioned -> excluded (workforce_not_provisioned), no employee',
    exists (select 1 from _run1 where organization_id = ob and outcome = 'excluded' and reason = 'workforce_not_provisioned') and not exists (select 1 from wfo.wfo_employee where organization_id = ob));
  perform pg_temp.chk('BF-06b E: marked as a technical account -> excluded (marked_non_employee), no employee',
    exists (select 1 from _run1 where organization_id = oe and outcome = 'excluded' and reason = 'marked_non_employee') and not exists (select 1 from wfo.wfo_employee where organization_id = oe));
  perform pg_temp.chk('BF-06c F: the account is not active (banned) -> excluded (account_not_active), no employee',
    exists (select 1 from _run1 where organization_id = ofx and outcome = 'excluded' and reason = 'account_not_active') and not exists (select 1 from wfo.wfo_employee where organization_id = ofx));
  perform pg_temp.chk('BF-06d A also administers C without it being A''s PRIMARY organization -> excluded (not_primary_organization), and A is not an employee of C',
    exists (select 1 from _run1 where organization_id = oc and auth_user_id = aa and outcome = 'excluded' and reason = 'not_primary_organization')
    and not exists (select 1 from wfo.wfo_employee where organization_id = oc and auth_user_id = aa));
  perform pg_temp.chk('BF-06e only ADMINISTRATORS are considered: every row in the report is a login that holds an active administrator role in that organization',
    not exists (select 1 from _run1 r where not exists (
      select 1 from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
      where ur.auth_user_id = r.auth_user_id and ur.organization_id = r.organization_id and ur.status and ro.role_code in ('ORG_ADMIN', 'DTS_CORE_ADMIN', 'WFO_ADMIN', 'HRADMIN', 'ADMIN', 'PLATFORM_ADMINISTRATOR'))));

  -- BF-07: writes nothing but employees and the log
  perform pg_temp.chk('BF-07a no login, profile, membership or grant was created, changed or removed by the run (identity counts unchanged)', pg_temp.identity_counts() = v_id, v_id || ' -> ' || pg_temp.identity_counts());
  perform pg_temp.chk('BF-07b exactly the created employees are logged, and each log row matches its employee (organization + Auth UUID)',
    (select count(*) from wfo.wfo_employee_backfill_log l join wfo.wfo_employee e on e.employee_id = l.employee_id and e.organization_id = l.organization_id and e.auth_user_id = l.auth_user_id
      where l.organization_id in (oa, og)) = 2
    and (select count(*) from wfo.wfo_employee_backfill_log where organization_id in (ob, oc, od, oe, ofx)) = 0);

  -- BF-08: no cross-organization leakage
  perform pg_temp.chk('BF-08 every created employee is in the organization where its login is the administrator and nowhere else',
    not exists (select 1 from wfo.wfo_employee e where e.auth_user_id = aa and e.organization_id <> oa) and not exists (select 1 from wfo.wfo_employee e where e.auth_user_id = ag and e.organization_id <> og));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. IDEMPOTENT -- BF-09
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_emp bigint := (select count(*) from wfo.wfo_employee); v_log bigint := (select count(*) from wfo.wfo_employee_backfill_log);
        v_num text := (select employee_number from wfo.wfo_employee where auth_user_id = pg_temp.cx('auth_a')::uuid and organization_id = pg_temp.cx('org_a')::bigint);
begin
  create temporary table _run2 on commit drop as select * from wfo.fn_backfill_organization_administrators(false);
  perform pg_temp.chk('BF-09a a second run creates NOTHING', not exists (select 1 from _run2 where outcome in ('created', 'would_create')) and (select count(*) from wfo.wfo_employee) = v_emp
    and (select count(*) from wfo.wfo_employee_backfill_log) = v_log);
  perform pg_temp.chk('BF-09b ...A and G are now reported has_employee, and A keeps the SAME employee number',
    (select count(*) from _run2 where outcome = 'has_employee' and organization_id in (pg_temp.cx('org_a')::bigint, pg_temp.cx('org_g')::bigint)) = 2
    and (select employee_number from wfo.wfo_employee where auth_user_id = pg_temp.cx('auth_a')::uuid and organization_id = pg_temp.cx('org_a')::bigint) = v_num);
  perform pg_temp.chk('BF-09c no Auth user has two employee records in one organization',
    not exists (select 1 from wfo.wfo_employee where auth_user_id is not null group by organization_id, auth_user_id having count(*) > 1));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 5. THE PLATFORM'S OWN ADMINISTRATOR -- BF-10 (what the migration did on the copy; a fact about that copy, not a fixture)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_admin uuid := pg_temp.cx('platform')::uuid; v_home bigint;
begin
  select uo.organization_id into v_home from admin.user_organization uo where uo.auth_user_id = v_admin and uo.is_primary and uo.status limit 1;
  perform pg_temp.chk('BF-10 REHEARSAL: the platform administrator is an employee of their PRIMARY organization if Workforce is provisioned there (the migration''s live target: DRUTHI-ROOT)',
    not admin.fn_effective_organization_application(v_home, pg_temp.app('WFO'))
    or exists (select 1 from wfo.wfo_employee e where e.auth_user_id = v_admin and e.organization_id = v_home),
    'organization ' || coalesce(v_home::text, 'none'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 6. NO NUMERIC IDENTITY IS AN INPUT OR AN OUTPUT -- BF-11, BF-12
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text;
begin
  select prosrc into v_src from pg_proc where oid = 'wfo.fn_backfill_organization_administrators(boolean)'::regprocedure;
  perform pg_temp.chk('BF-11b it identifies administrators by admin.user_role.auth_user_id and never by the legacy user_id (the only legacy read is the profile row, for data)',
    v_src ~ 'ur\.auth_user_id' and v_src !~ 'ur\.user_id' and v_src !~ 'fn_caller_user_id');
  perform pg_temp.chk('BF-12 the employee is created through wfo.fn_create_employee_record, the one insertion point -- there is no direct insert into wfo_employee in the function',
    v_src ~ 'fn_create_employee_record' and v_src !~ 'insert\s+into\s+wfo\.wfo_employee\s*\(');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
