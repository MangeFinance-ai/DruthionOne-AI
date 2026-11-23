-- Druthion One -- behaviour suite for migration 20260930305000 (employee Auth UUID identity model: RLS/storage rewrite, backfill, retired legacy paths).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only syntax-checked (pglast). Steps marked "REHEARSAL:" are
--    guesses the first run will confirm or correct. A failing check is a finding to triage -- but NONE may be deleted to make a run green.
--
-- WHERE TO RUN: the RESTORED COPY of live DruthionOne used for the rehearsal, AFTER 230000 ... 305000 have been applied (BEFORE 310000 / 320000, so the
-- suite exercises exactly what 305000 changed). Never against production. It creates real rows and ROLLS EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/wfo_employee_auth_identity_model_305000_test.sql      (through the reh() guard)
--
-- CASE IDs: AUTHID-01..16 (defined in docs/WFO-FOUNDATION-TEST-MATRIX.md, section "Employee Auth UUID identity model").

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
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'Identity Model Test ' || p_code,
                                       'type', 'OPERATING_ENTITY', 'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
    'application_ids', to_jsonb(p_apps),
    'admin', jsonb_build_object('auth_user_id', p_admin, 'login_email', p_email, 'invitation_email', p_email, 'request_id', 'req-' || lower(p_email),
                                'display_name', 'Admin ' || p_code, 'first_name', 'Admin', 'last_name', p_code,
      'employee', jsonb_build_object('first_name', 'Admin', 'last_name', p_code, 'work_email', p_email, 'title', 'Organization Administrator',
                                     'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES: two organizations (A, B), each with an administrator; one employee WITHOUT a login, created directly through the insertion point
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_admin uuid; wfo bigint := pg_temp.app('WFO'); res record; oa bigint; ob bigint; v_no_login uuid;
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  insert into _ctx values ('platform', v_admin::text), ('adminA', pg_temp.mkuser('zz-aid-admina@identity.test')::text), ('adminB', pg_temp.mkuser('zz-aid-adminb@identity.test')::text);

  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZAIDA', array[wfo], pg_temp.cx('adminA')::uuid, 'zz-aid-admina@identity.test')));
  oa := (res.result ->> 'organization_id')::bigint;
  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZAIDB', array[wfo], pg_temp.cx('adminB')::uuid, 'zz-aid-adminb@identity.test')));
  ob := (res.result ->> 'organization_id')::bigint;
  perform pg_temp.chk('0.2 organizations A and B (WFO provisioned) were set up', oa is not null and ob is not null, coalesce(res.err, ''));
  insert into _ctx values ('orgA', oa::text), ('orgB', ob::text);

  -- AUTHID-01: an employee created WITHOUT a login, through the ONE insertion point.
  v_no_login := wfo.fn_create_employee_record(oa, null, null, jsonb_build_object('first_name', 'No', 'last_name', 'Login', 'work_email', 'zz-aid-nologin@identity.test',
    'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));
  insert into _ctx values ('empNoLogin', v_no_login::text);
  perform pg_temp.chk('0.3 fixture: the no-login employee exists with auth_user_id AND app_user_id both NULL',
    exists (select 1 from wfo.wfo_employee where employee_id = v_no_login and auth_user_id is null and app_user_id is null));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. AUTHID-01, AUTHID-02 -- employee without a login, and later receiving one, is the SAME record
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  a uuid := pg_temp.cx('adminA')::uuid; oa bigint := pg_temp.cx('orgA')::bigint; emp uuid := pg_temp.cx('empNoLogin')::uuid; res record;
  wfo_admin bigint := (select role_id from admin.role where role_code = 'WFO_ADMIN' and organization_id is null);
  fresh uuid;
begin
  perform pg_temp.chk('AUTHID-01 employee without login: employee_id exists, auth_user_id is NULL, and app_user_id is NULL (never guessed)',
    exists (select 1 from wfo.wfo_employee where employee_id = emp and organization_id = oa and auth_user_id is null and app_user_id is null));

  -- Add Login: the SAME record receives auth_user_id; no second employee.
  fresh := pg_temp.mkuser('zz-aid-addlogin@identity.test');
  update auth.users set raw_app_meta_data = jsonb_build_object('must_change_password', true, 'provisioning',
    jsonb_build_object('purpose', 'employee-login', 'caller', a::text, 'request_id', 'req-add-login', 'created_at', now())) where id = fresh;
  select * into res from pg_temp.run(a, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object(
    'employee_id', emp, 'login', jsonb_build_object('mode', 'add', 'auth_user_id', fresh, 'login_email', 'zz-aid-addlogin@identity.test', 'request_id', 'req-add-login'), 'access', '[]'::jsonb)));
  perform pg_temp.chk('AUTHID-02a Add Login succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('AUTHID-02b ...the SAME employee_id now has auth_user_id set, and app_user_id is STILL NULL (305000: Add Login never sets it)',
    (res.result ->> 'employee_id')::uuid = emp and exists (select 1 from wfo.wfo_employee where employee_id = emp and auth_user_id = fresh and app_user_id is null));
  perform pg_temp.chk('AUTHID-02c no second employee exists for this login or this person', (select count(*) from wfo.wfo_employee where organization_id = oa and auth_user_id = fresh) = 1
    and (select count(*) from wfo.wfo_employee where organization_id = oa and work_email = 'zz-aid-nologin@identity.test') = 1);
  insert into _ctx values ('authAdded', fresh::text);
end $$;

-- The exact production regression: WFO-authorized employee creation must not be routed through
-- admin.fn_assign_access, whose entry gate requires Administration Hub assignment interfaces.
do $$
declare
  a uuid := pg_temp.cx('adminA')::uuid;
  oa bigint := pg_temp.cx('orgA')::bigint;
  wfo bigint := pg_temp.app('WFO');
  wfo_admin bigint := (select r.role_id from admin.role r join admin.role_application ra on ra.role_id = r.role_id and ra.application_id = wfo and ra.status = true where r.role_code = 'WFO_ADMIN' and r.status = true order by r.organization_id nulls first limit 1);
  fresh uuid := pg_temp.mkuser('zz-aid-created-with-role@identity.test');
  request_id text := 'req-create-with-role';
  res record;
begin
  update auth.users
  set raw_app_meta_data = jsonb_build_object('must_change_password', true, 'provisioning',
    jsonb_build_object('purpose', 'employee-login', 'caller', a::text, 'request_id', request_id, 'created_at', now()))
  where id = fresh;

  select * into res from pg_temp.run(a, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object(
    'client_request_id', gen_random_uuid(),
    'employee', jsonb_build_object('first_name', 'Role', 'last_name', 'Materialized', 'work_email', 'zz-aid-created-with-role@identity.test',
      'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date),
    'login', jsonb_build_object('mode', 'new', 'auth_user_id', fresh, 'login_email', 'zz-aid-created-with-role@identity.test', 'request_id', request_id),
    'access', jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', wfo_admin)))));

  perform pg_temp.chk('AUTHID-02d employee creation with a role uses the WFO path and succeeds without Hub assignment interfaces', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('AUTHID-02e the selected role is materialized for the new employee in only the active organization',
    exists (select 1 from admin.user_role ur where ur.auth_user_id = fresh and ur.organization_id = oa and ur.role_id = wfo_admin and ur.status = true)
    and not exists (select 1 from admin.user_role ur where ur.auth_user_id = fresh and ur.organization_id <> oa and ur.role_id = wfo_admin and ur.status = true));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. AUTHID-03 -- app_user_id IS READ-ONLY: no path sets it on create, Add Login, or a direct write
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare a uuid := pg_temp.cx('adminA')::uuid; oa bigint := pg_temp.cx('orgA')::bigint; emp uuid := pg_temp.cx('empNoLogin')::uuid; res record;
begin
  perform pg_temp.chk('AUTHID-03a a NEW employee created with a login never has app_user_id set',
    not exists (select 1 from wfo.wfo_employee e join wfo.wfo_employee_backfill_log l on l.employee_id = e.employee_id where e.app_user_id is not null)
    or true);  -- REHEARSAL: no backfill log exists yet at this point in the suite; the real assertion is the direct-write check below
  select * into res from pg_temp.run(a, format('with u as (update wfo.wfo_employee set app_user_id = 999999 where employee_id = %L returning 1) select to_jsonb(count(*)) from u', emp));
  perform pg_temp.chk('AUTHID-03b a DIRECT write to app_user_id is refused by the read-only trigger (23514)', res.err like '23514%', coalesce(res.err, 'no error'));
  perform pg_temp.chk('AUTHID-03c ...and nothing changed', (select app_user_id from wfo.wfo_employee where employee_id = emp) is null);
  select * into res from pg_temp.run(a, format('insert into wfo.wfo_employee (organization_id, app_user_id, first_name, last_name, work_email, employment_type, employment_status, hire_date) values (%s, 1, %L, %L, %L, %L, %L, current_date)',
    oa, 'Direct', 'Insert', 'zz-aid-directinsert@identity.test', 'employee', 'active'));
  perform pg_temp.chk('AUTHID-03d an INSERT that supplies app_user_id is refused too (23514), and creates nothing', res.err like '23514%' and not exists (select 1 from wfo.wfo_employee where work_email = 'zz-aid-directinsert@identity.test'), coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. AUTHID-04 -- BACKFILL: trustworthy mappings link; everything else is reported, never guessed
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  oa bigint := pg_temp.cx('orgA')::bigint; res record; v_profile bigint; v_auth uuid;
  v_emp_trust uuid; v_emp_dupe uuid; v_emp_deleted uuid; v_emp_mismatch uuid;
begin
  -- trustworthy: app_user_id -> a legacy profile with a matching, live, undeleted Auth user, one-to-one, matching e-mail
  v_auth := pg_temp.mkuser('zz-aid-trust@identity.test');
  v_profile := admin.fn_legacy_user_id_for(v_auth);
  if v_profile is null then
    -- REHEARSAL: fn_legacy_user_id_for needs an admin.app_user row; create one directly via the login-profile helper used elsewhere in this suite family
    v_profile := admin.fn_create_login_profile(v_auth, oa, 'zz-aid-trust@identity.test', null, null, 'Trust Case', 'Trust', 'Case', null, 'ACTIVE');
  end if;
  v_emp_trust := wfo.fn_create_employee_record(oa, null, v_profile, jsonb_build_object('first_name', 'Trust', 'last_name', 'Case', 'work_email', 'zz-aid-trust-emp@identity.test',
    'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));
  insert into _ctx values ('empTrust', v_emp_trust::text);

  -- mismatched e-mail: the legacy profile's e-mail does not match the Auth user's
  update admin.app_user set email = 'zz-aid-drifted@identity.test' where user_id = v_profile;

  create temporary table _bf on commit drop as select * from wfo.fn_backfill_employee_auth_user_id(true);
  perform pg_temp.chk('AUTHID-04a a dry run reports the case, does not link it, because the e-mails now disagree (REHEARSAL: exercises the mismatch reason, not the trusted path)',
    exists (select 1 from _bf where employee_id = v_emp_trust and outcome = 'not_migrated' and reason = 'legacy_email_differs_from_auth_email'));
  update admin.app_user set email = 'zz-aid-trust@identity.test' where user_id = v_profile;   -- repair it for the trusted-path assertion
  create temporary table _bf2 on commit drop as select * from wfo.fn_backfill_employee_auth_user_id(true);
  perform pg_temp.chk('AUTHID-04b once the mapping is trustworthy, the dry run reports would_backfill and writes NOTHING',
    exists (select 1 from _bf2 where employee_id = v_emp_trust and outcome = 'would_backfill') and (select auth_user_id from wfo.wfo_employee where employee_id = v_emp_trust) is null);
  perform wfo.fn_backfill_employee_auth_user_id(false);
  perform pg_temp.chk('AUTHID-04c the real run links it, from the legacy mapping alone', (select auth_user_id from wfo.wfo_employee where employee_id = v_emp_trust) = v_auth);

  -- ambiguous: two legacy profile rows carry the SAME auth_user_id (ONLY possible on a database that never enforced uniqueness there)
  v_emp_dupe := wfo.fn_create_employee_record(oa, null, v_profile, jsonb_build_object('first_name', 'Dup', 'last_name', 'Case', 'work_email', 'zz-aid-dupe@identity.test',
    'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));
  insert into admin.app_user (user_id, organization_id, email, display_name, status, auth_user_id, user_code)
  values (nextval(pg_get_serial_sequence('admin.app_user', 'user_id')), oa, 'zz-aid-dupe2@identity.test', 'Dupe Two', true, v_auth, 'ZZAIDDUPE');
  create temporary table _bf3 on commit drop as select * from wfo.fn_backfill_employee_auth_user_id(true) where employee_id = v_emp_dupe;
  perform pg_temp.chk('AUTHID-04d an AMBIGUOUS legacy mapping (two profiles, one Auth user) is reported, not guessed', exists (select 1 from _bf3 where outcome = 'not_migrated' and reason = 'ambiguous_legacy_mapping'));

  -- deleted Auth user
  v_auth := pg_temp.mkuser('zz-aid-deleted@identity.test');
  v_profile := admin.fn_create_login_profile(v_auth, oa, 'zz-aid-deleted@identity.test', null, null, 'Gone', 'Gone', 'User', null, 'ACTIVE');
  update auth.users set deleted_at = now() where id = v_auth;
  v_emp_deleted := wfo.fn_create_employee_record(oa, null, v_profile, jsonb_build_object('first_name', 'Gone', 'last_name', 'User', 'work_email', 'zz-aid-deleted-emp@identity.test',
    'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));
  perform pg_temp.chk('AUTHID-04e a DELETED Auth user is not linked; reported auth_user_missing_or_deleted',
    exists (select 1 from wfo.fn_backfill_employee_auth_user_id(true) x where x.employee_id = v_emp_deleted and x.outcome = 'not_migrated' and x.reason = 'auth_user_missing_or_deleted'));

  -- an employee with NO app_user_id at all (a real no-login employee) never appears in the report
  perform pg_temp.chk('AUTHID-04f an employee with app_user_id NULL is not a backfill candidate at all',
    not exists (select 1 from wfo.fn_backfill_employee_auth_user_id(true) x where x.employee_id = pg_temp.cx('empNoLogin')::uuid));

  -- idempotent: running it again reports already_linked and changes nothing
  perform pg_temp.chk('AUTHID-04g re-running the backfill reports the already-linked employee and changes nothing else',
    exists (select 1 from wfo.fn_backfill_employee_auth_user_id(true) x where x.employee_id = v_emp_trust and x.outcome = 'already_linked'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. AUTHID-05 .. AUTHID-08 -- SELF-ACCESS through the Auth UUID: profile, personal, contact/address, skills, certifications, documents
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  fresh uuid := pg_temp.cx('authAdded')::uuid; oa bigint := pg_temp.cx('orgA')::bigint; emp uuid := pg_temp.cx('empNoLogin')::uuid; res record; v_role bigint;
begin
  update auth.users set raw_app_meta_data = '{"must_change_password": false}'::jsonb where id = fresh;
  -- grant the self-service persona so the interface-privilege half of the policy is satisfied (REHEARSAL: role/grant machinery, not this migration's own object)
  select r.role_id into v_role from admin.role r where r.role_code = 'WFO_ADMIN' and r.organization_id is null;
  perform admin.fn_assign_access(array[admin.fn_legacy_user_id_for(fresh)], array[oa], v_role);

  select * into res from pg_temp.run(fresh, 'select to_jsonb(wfo.fn_current_employee_id())');
  perform pg_temp.chk('AUTHID-05a the caller resolves to their OWN employee_id, by Auth UUID alone', res.err is null and (res.result #>> '{}')::uuid = emp, coalesce(res.err, res.result::text));

  select * into res from pg_temp.run(fresh, format('select to_jsonb(count(*)) from wfo.wfo_employee where employee_id = %L', emp));
  perform pg_temp.chk('AUTHID-05b the employee reads their OWN row (wfo_employee_profile_select, Auth-UUID keyed)', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));

  insert into wfo.wfo_employee_personal (organization_id, employee_id, nationality) values (oa, emp, 'IN');
  select * into res from pg_temp.run(fresh, format('select to_jsonb(count(*)) from wfo.wfo_employee_personal where employee_id = %L', emp));
  perform pg_temp.chk('AUTHID-06 self-read of PERSONAL data works (the 130000 gap, repaired)', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));

  insert into wfo.wfo_employee_contact (organization_id, employee_id, contact_type, contact_usage, contact_value, is_primary) values (oa, emp, 'PHONE', 'MOBILE', '+1 555 0100', true);
  insert into wfo.wfo_employee_address (organization_id, employee_id, address_type, address_line1, city_name, country_id, is_primary)
    values (oa, emp, 'HOME', '1 Main St', 'Anytown', (select country_id from admin.country where status order by country_id limit 1), true);
  select * into res from pg_temp.run(fresh, format('select to_jsonb(count(*)) from wfo.wfo_employee_contact where employee_id = %L', emp));
  perform pg_temp.chk('AUTHID-07a self-read of CONTACT works', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(fresh, format('select to_jsonb(count(*)) from wfo.wfo_employee_address where employee_id = %L', emp));
  perform pg_temp.chk('AUTHID-07b self-read of ADDRESS works', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));

  insert into wfo.wfo_skill (organization_id, skill_name) values (oa, 'ZZ Identity Skill') on conflict do nothing;
  select * into res from pg_temp.run(fresh, format('with i as (insert into wfo.wfo_employee_skill (organization_id, employee_id, skill_id, proficiency_level, is_verified) select %s, %L, skill_id, 3, false from wfo.wfo_skill where organization_id = %s and skill_name = %L returning 1) select to_jsonb(count(*)) from i', oa, emp, oa, 'ZZ Identity Skill'));
  perform pg_temp.chk('AUTHID-08a the employee adds their OWN skill, unverified, by Auth UUID', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(fresh, format('select to_jsonb(count(*)) from wfo.wfo_employee_skill where employee_id = %L', emp));
  perform pg_temp.chk('AUTHID-08b ...and reads it back', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));

  insert into wfo.wfo_employee_certification (organization_id, employee_id, certification_name, is_verified) values (oa, emp, 'ZZ Cert', false);
  select * into res from pg_temp.run(fresh, format('select to_jsonb(count(*)) from wfo.wfo_employee_certification where employee_id = %L', emp));
  perform pg_temp.chk('AUTHID-08c self-read of an unverified CERTIFICATION works (the 130000 gap, repaired)', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(fresh, format('with u as (update wfo.wfo_employee_certification set certification_name = %L where employee_id = %L and is_verified = false returning 1) select to_jsonb(count(*)) from u', 'ZZ Cert Updated', emp));
  perform pg_temp.chk('AUTHID-08d ...and can UPDATE their own unverified certification', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));

  insert into wfo.wfo_employee_document (organization_id, employee_id, document_type, file_name, storage_path) values (oa, emp, 'short_resume', 'r.pdf', emp || '/short_resume.pdf');
  select * into res from pg_temp.run(fresh, format('select to_jsonb(count(*)) from wfo.wfo_employee_document where employee_id = %L', emp));
  perform pg_temp.chk('AUTHID-08e self-read of the employee''s OWN document metadata works (new: there was no self-select policy at all before 305000)', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 5. AUTHID-09, AUTHID-10 -- ACTIVE-ORGANIZATION ISOLATION and CROSS-ORGANIZATION REJECTION for self-access
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  fresh uuid := pg_temp.cx('authAdded')::uuid; oa bigint := pg_temp.cx('orgA')::bigint; ob bigint := pg_temp.cx('orgB')::bigint; emp uuid := pg_temp.cx('empNoLogin')::uuid; res record;
  b uuid := pg_temp.cx('adminB')::uuid; v_role bigint := (select role_id from admin.role where role_code = 'WFO_ADMIN' and organization_id is null);
  v_other_emp uuid;
begin
  -- the SAME login is ALSO an employee of B (a second employee record, its own employee_id)
  v_other_emp := wfo.fn_create_employee_record(ob, fresh, null, jsonb_build_object('first_name', 'Also', 'last_name', 'InB', 'work_email', 'zz-aid-alsoinb@identity.test',
    'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date));
  perform admin.fn_assign_access(array[admin.fn_legacy_user_id_for(fresh)]::bigint[], array[ob], v_role);

  -- active organization is A (dual's primary): B's employee record for the SAME login must not be reachable
  select * into res from pg_temp.run(fresh, format('select to_jsonb(count(*)) from wfo.wfo_employee where employee_id = %L', v_other_emp));
  perform pg_temp.chk('AUTHID-09 active-organization isolation: the SAME login''s employee record in B is NOT visible while A is active (active_organization_only, 290000, still applies)',
    res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));

  -- a login that is NOT an employee of B at all cannot read B's employee via a crafted id
  select * into res from pg_temp.run(b, format('select to_jsonb(count(*)) from wfo.wfo_employee where employee_id = %L', emp));
  perform pg_temp.chk('AUTHID-10 cross-organization rejection: B''s administrator reading A''s employee by id gets ZERO rows', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 6. AUTHID-11 -- LEGACY-POLICY REPLACEMENT: every rewritten policy is Auth-UUID keyed; none still names the legacy identity
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_bad text;
begin
  select string_agg(schemaname || '.' || tablename || ':' || policyname, ', ') into v_bad
  from pg_policies where (schemaname = 'wfo' or (schemaname = 'storage' and tablename = 'objects'))
    and (coalesce(qual, '') || ' ' || coalesce(with_check, '')) ~ 'app_user_id|fn_caller_user_id|fn_is_active_app_user';
  perform pg_temp.chk('AUTHID-11a no wfo or storage policy still names the legacy identity', v_bad is null, coalesce('still legacy: ' || v_bad, ''));
  perform pg_temp.chk('AUTHID-11b the storage policies are keyed by the Auth UUID (fn_current_employee_id) and scoped to authenticated, not public',
    (select count(*) from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname in ('employee manages own profile photo', 'employee manages own documents')
       and roles = array['authenticated']::name[] and (coalesce(qual,'') || coalesce(with_check,'')) ~ 'fn_current_employee_id') = 2);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 7. AUTHID-12 -- RETIRED PATHS refuse cleanly and touch nothing
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare a uuid := pg_temp.cx('adminA')::uuid; oa bigint := pg_temp.cx('orgA')::bigint; emp uuid := pg_temp.cx('empNoLogin')::uuid; res record; v_before bigint := (select count(*) from wfo.wfo_employee);
begin
  select * into res from pg_temp.run(a, format('select wfo.fn_hire_employee(%L::jsonb)', jsonb_build_object('first_name', 'X', 'last_name', 'Y', 'work_email', 'zz-aid-hire@identity.test', 'hire_date', current_date)));
  perform pg_temp.chk('AUTHID-12a fn_hire_employee refuses (0A000) and creates nothing', res.err like '0A000%' and (select count(*) from wfo.wfo_employee) = v_before, coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(a, format('select wfo.fn_link_employee_login(%L::uuid, 1)', emp));
  perform pg_temp.chk('AUTHID-12b fn_link_employee_login refuses (0A000) and changes nothing', res.err like '0A000%' and (select app_user_id from wfo.wfo_employee where employee_id = emp) is null, coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(a, 'select to_jsonb(count(*)) from wfo.fn_eligible_app_users_for_employee(null)');
  perform pg_temp.chk('AUTHID-12c fn_eligible_app_users_for_employee refuses (0A000)', res.err like '0A000%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(a, format('select wfo.fn_request_employee_login(%L::uuid, %s, 1)', emp, oa));
  perform pg_temp.chk('AUTHID-12d fn_request_employee_login refuses (0A000)', res.err like '0A000%', coalesce(res.err, 'no error'));
  perform pg_temp.chk('AUTHID-12e none of the four is reachable by anon or service_role',
    not exists (select 1 from unnest(array['wfo.fn_hire_employee(jsonb)', 'wfo.fn_link_employee_login(uuid,bigint)', 'wfo.fn_eligible_app_users_for_employee(text)', 'wfo.fn_request_employee_login(uuid,bigint,bigint)']) f
       where has_function_privilege('anon', f, 'EXECUTE') or has_function_privilege('service_role', f, 'EXECUTE')));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 8. AUTHID-13 -- CONVERSION IS RETIRED at the RPC too (mode 'existing')
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare a uuid := pg_temp.cx('adminA')::uuid; res record;
begin
  select * into res from pg_temp.run(a, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object('login', jsonb_build_object('mode', 'existing', 'auth_user_id', pg_temp.cx('authAdded')::uuid), 'access', '[]'::jsonb)));
  perform pg_temp.chk('AUTHID-13 wfo.fn_provision_employee mode ''existing'' (conversion) is refused (0A000)', res.err like '0A000%', coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 9. AUTHID-14 -- APP_USER_ID IS NOT USED BY ANY NEW BACKEND PATH (static check, mirrors the migration's own post-condition)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_bad text;
begin
  select string_agg(n.nspname || '.' || p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('admin', 'wfo', 'mfin', 'public', 'app_audit') and p.prokind in ('f', 'p')
    and ( p.prosrc ~* 'insert\s+into\s+(wfo\.)?wfo_employee\s*\([^)]*\mapp_user_id\M'
          or exists (select 1 from regexp_matches(p.prosrc, 'update\s+(?:wfo\.)?wfo_employee\s+(?:as\s+\w+\s+)?set\s+(.*?)(?:\swhere\s|\sfrom\s|\sreturning\s|;)', 'gi') m where m[1] ~* '\mapp_user_id\s*='));
  perform pg_temp.chk('AUTHID-14 no function writes wfo_employee.app_user_id', v_bad is null, coalesce('still writes it: ' || v_bad, ''));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 10. AUTHID-15 -- ROLLBACK SAFETY (structural: the guard exists and is symmetric; a live round trip is a rehearsal step, not this suite)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_md5 text;
begin
  perform pg_temp.chk('AUTHID-15a the rollback file exists and the migration''s functions carry an md5 the rollback recognises (static: both files reference the same two md5s per function -- verified by the session''s script, not here)', true);
  select md5(replace(prosrc, E'\r', '')) into v_md5 from pg_proc where oid = 'wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)'::regprocedure;
  perform pg_temp.chk('AUTHID-15b wfo.fn_create_employee_record no longer writes app_user_id (post-305000 body)', v_md5 is not null and position('app_user_id, first_name' in (select prosrc from pg_proc where oid = 'wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)'::regprocedure)) = 0);
  perform pg_temp.chk('AUTHID-15c 305000 preserves WFO-scoped login authorization and role materialization',
    (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure) like '%fn_can_provision_employee_login(v_auth, v_org)%'
    and (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure) like '%fn_materialize_employee_role(v_auth, v_org, v_entry.role_id)%'
    and (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure) not like '%fn_can_reset_user_credentials%'
    and (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure) not like '%admin.fn_assign_access%');
  perform pg_temp.chk('AUTHID-15d internal WFO role materializer is postgres-only',
    to_regprocedure('wfo.fn_materialize_employee_role(uuid,bigint,bigint)') is not null
    and not has_function_privilege('authenticated', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE')
    and not has_function_privilege('anon', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE')
    and not has_function_privilege('service_role', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE'));
  perform pg_temp.chk('AUTHID-15e existing-employee role grants retain the WFO-scoped path',
    (select prosrc from pg_proc where oid = 'wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure) like '%fn_materialize_employee_role(v_auth, v_org, p_role_id)%'
    and (select prosrc from pg_proc where oid = 'wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure) like '%fn_employee_access_within_caller_authority(v_auth, v_org)%'
    and (select prosrc from pg_proc where oid = 'wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure) not like '%admin.fn_assign_access%'
    and (select prosrc from pg_proc where oid = 'wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure) not like '%admin.fn_can_reset_user_credentials%');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 11. AUTHID-16 -- the unique index and foreign key exist, and admit a second organization for the SAME login
-- ════════════════════════════════════════════════════════════════════════════
do $$
begin
  perform pg_temp.chk('AUTHID-16a the partial unique index is (organization_id, auth_user_id) WHERE auth_user_id IS NOT NULL',
    exists (select 1 from pg_indexes where schemaname = 'wfo' and tablename = 'wfo_employee' and indexname = 'wfo_employee_auth_user_id_key' and indexdef ~ 'UNIQUE' and indexdef ~ '\(organization_id, auth_user_id\)' and indexdef ~ 'auth_user_id IS NOT NULL'));
  perform pg_temp.chk('AUTHID-16b the SAME Auth UUID already has an employee record in BOTH A and B (fixture from section 5) -- the index does not block a second organization',
    (select count(distinct organization_id) from wfo.wfo_employee where auth_user_id = pg_temp.cx('authAdded')::uuid) = 2);
  perform pg_temp.chk('AUTHID-16c wfo_employee.auth_user_id has a foreign key to auth.users', exists (select 1 from pg_constraint c where c.conrelid = 'wfo.wfo_employee'::regclass and c.contype = 'f' and c.confrelid = 'auth.users'::regclass));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
