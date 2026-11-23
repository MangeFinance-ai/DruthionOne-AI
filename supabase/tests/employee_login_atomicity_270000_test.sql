-- Druthion One -- behaviour suite for migration 20260930270000 (atomic, provenance-checked employee login provisioning; Add Login).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only syntax-checked (pglast).
--    Steps marked "REHEARSAL:" are guesses about live data that the first run will confirm or correct. A failing check is a
--    finding to triage, not necessarily a defect in the migration -- but NONE may be deleted to make a run green.
--
-- WHERE TO RUN: the RESTORED COPY of live DruthionOne used for the rehearsal, AFTER 230000, 240000, 250000, 260000 and 270000 have
-- been applied to it. Never against production. It creates real rows (organizations, auth.users, memberships, roles) and ROLLS
-- EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/employee_login_atomicity_270000_test.sql      (through the reh() guard)
--
-- HOW A CALLER IS SIMULATED. pg_temp.run() sets request.jwt.claims (so auth.uid() is that login) and `role authenticated`, exactly what
-- PostgREST does, runs ONE statement, and returns its jsonb result or the error -- caught in a subtransaction, so a refused call
-- also proves the function left nothing behind. HOW THE EDGE FUNCTION IS SIMULATED. The Edge Function mints the Auth user with the
-- service-role key and stamps app_metadata.provisioning; pg_temp.mkuser_for() inserts an identical row, and its variants build the
-- identities the guard must REFUSE (no stamp, another caller, another request, another purpose, stale, stamped only in user_metadata).
--
-- WHAT IS NOT HERE, and where it is covered: the Auth Admin call that sets the password and must_change_password in the SAME
-- createUser call, and the deletion of the minted account on failure, are Edge Function behaviour -- supabase/functions/provision-employee/
-- index.test.ts (mock-proven) and rehearsal step R8b (real Auth). This file proves what the DATABASE guarantees.
--
-- COVERAGE
--   1  catalog: functions, ACLs, no numeric key read from the payload         5  Add Login to an existing employee
--   2  G1: employee + login + membership + role grant, audited                6  no duplicate employee; active-organization isolation
--   3  G1: rollback at EACH failure point (pre-check, employee step, credential gate)
--   4  G2: provenance mismatch is refused, in seven variants

begin;

create temporary table _t   (name text, passed boolean, detail text) on commit drop;
create temporary table _ctx (k text primary key, v text)            on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;
create function pg_temp.cx(p_k text) returns text language sql as $$ select v from _ctx where k = p_k $$;
create function pg_temp.app(p_code text) returns bigint language sql as $$ select application_id from admin.application where application_code = p_code $$;

-- A live Auth identity with NO provisioning stamp (a dashboard-created user, a crashed run's orphan).
create function pg_temp.mkuser(p_email text) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now());
  return v;
end $$;

-- An identity stamped the way the provision-employee Edge Function stamps one. The variants exist to build what must be REFUSED.
create function pg_temp.mkuser_for(p_email text, p_caller uuid, p_request text default null, p_purpose text default 'employee-login', p_age interval default interval '0 seconds')
returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_app_meta_data)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now() - p_age, now(),
          jsonb_build_object('must_change_password', true, 'provisioning',
            jsonb_build_object('purpose', p_purpose, 'caller', p_caller::text, 'request_id', coalesce(p_request, 'req-' || lower(p_email)), 'created_at', now() - p_age)));
  return v;
end $$;

-- A stamp placed in USER metadata (which the user controls) instead of app metadata (service-role only): must never count.
create function pg_temp.mkuser_usermeta(p_email text, p_caller uuid) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_user_meta_data)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now(),
          jsonb_build_object('provisioning', jsonb_build_object('purpose', 'employee-login', 'caller', p_caller::text, 'request_id', 'req-' || lower(p_email))));
  return v;
end $$;

-- Run ONE statement as a signed-in login. result = the statement's single jsonb value; err = 'SQLSTATE: message'.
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

create function pg_temp.prov(p_uid uuid, p_payload jsonb, out result jsonb, out err text) language sql as $$
  select r.result, r.err from pg_temp.run(p_uid, format('select wfo.fn_provision_employee(%L::jsonb)', p_payload)) r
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
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'Login Atomicity Test ' || p_code,
                                       'type', 'OPERATING_ENTITY', 'country_id', g.country_id, 'state_id', g.state_id, 'city_id', g.city_id,
                                       'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
    'application_ids', to_jsonb(p_apps),
    'admin', jsonb_build_object('auth_user_id', p_admin, 'login_email', p_email, 'invitation_email', p_email, 'request_id', 'req-' || lower(p_email),
                                'display_name', 'Admin ' || p_code, 'first_name', 'Admin', 'last_name', p_code,
      'employee', jsonb_build_object('first_name', 'Admin', 'last_name', p_code, 'work_email', p_email, 'title', 'Organization Administrator',
                                     'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))
  from pg_temp.geo() g
$$;

-- Create-employee payload (modes none | new). request_id matches pg_temp.mkuser_for's default.
create function pg_temp.emp_payload(p_first text, p_email text, p_mode text, p_auth uuid, p_access jsonb, p_request text default null, p_extra jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object(
    'employee', jsonb_build_object('first_name', p_first, 'last_name', 'Tester', 'work_email', p_email, 'employment_type', 'employee',
                                   'employment_status', 'active', 'hire_date', current_date) || p_extra,
    'login', jsonb_build_object('mode', p_mode, 'auth_user_id', p_auth, 'login_email', p_email, 'request_id', coalesce(p_request, 'req-' || lower(p_email))),
    'access', p_access)
$$;

-- Add-Login payload: an EXISTING employee, no employee details.
create function pg_temp.add_payload(p_employee uuid, p_email text, p_auth uuid, p_access jsonb, p_request text default null) returns jsonb language sql as $$
  select jsonb_build_object('employee_id', p_employee,
    'login', jsonb_build_object('mode', 'add', 'auth_user_id', p_auth, 'login_email', p_email, 'request_id', coalesce(p_request, 'req-' || lower(p_email))),
    'access', p_access)
$$;

-- "employees/profiles/memberships/roles" keyed by ONE Auth UUID. '0/0/0/0' = the call left nothing behind for that identity.
create function pg_temp.footprint(p_auth uuid) returns text language sql as $$
  select concat_ws('/',
    (select count(*) from wfo.wfo_employee where auth_user_id = p_auth),
    (select count(*) from admin.app_user where auth_user_id = p_auth),
    (select count(*) from admin.user_organization where auth_user_id = p_auth),
    (select count(*) from admin.user_role where auth_user_id = p_auth))
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES: a platform administrator to act as; two organizations (each with MFIN + WFO) and their administrators.
-- REHEARSAL: the platform administrator is discovered, not named -- any confirmed administrator on the copy will do.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_admin uuid; v_wfo bigint := pg_temp.app('WFO'); v_a record; v_b record; v_role bigint; ob bigint;
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  perform pg_temp.chk('0.2 the applications the suite needs exist (ROOT, MFIN, WFO)', pg_temp.app('ROOT') is not null and pg_temp.app('MFIN') is not null and v_wfo is not null);
  insert into _ctx values ('platform', v_admin::text),
    ('adminA', pg_temp.mkuser_for('zz-la-admin@atomic.test', v_admin)::text), ('adminB', pg_temp.mkuser_for('zz-lb-admin@atomic.test', v_admin)::text),
    ('nobody', pg_temp.mkuser('zz-nobody@atomic.test')::text);

  select * into v_a from pg_temp.run(v_admin::uuid, format('select admin.fn_complete_organization_setup(%L::jsonb)',
    pg_temp.setup_payload('ZZLA', array[pg_temp.app('MFIN'), v_wfo], pg_temp.cx('adminA')::uuid, 'zz-la-admin@atomic.test')));
  select * into v_b from pg_temp.run(v_admin::uuid, format('select admin.fn_complete_organization_setup(%L::jsonb)',
    pg_temp.setup_payload('ZZLB', array[pg_temp.app('MFIN'), v_wfo], pg_temp.cx('adminB')::uuid, 'zz-lb-admin@atomic.test')));
  perform pg_temp.chk('0.3 both organizations were set up', v_a.err is null and v_b.err is null, coalesce(v_a.err, '') || coalesce(v_b.err, ''));
  ob := (v_b.result ->> 'organization_id')::bigint;
  insert into _ctx values ('orgA', (v_a.result ->> 'organization_id')), ('orgB', ob::text);

  -- REHEARSAL: a Workforce role that is NOT an administrator template, enabled for organization B (falls back to the WFO administrator).
  select r.role_id into v_role from admin.role r
   join admin.role_application ra on ra.role_id = r.role_id and ra.application_id = v_wfo and ra.status
   join admin.organization_role oro on oro.organization_id = ob and oro.role_id = r.role_id and oro.status
   where r.status and r.role_code <> 'ADMIN' and (r.organization_id is null or r.organization_id = ob)
   order by (r.role_code like '%ADMIN'), r.role_id limit 1;
  perform pg_temp.chk('0.4 a WFO role is enabled for organization B to assign', v_role is not null);
  insert into _ctx values ('wfoRole', v_role::text);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. CATALOG
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare b uuid := pg_temp.cx('adminB')::uuid; n uuid := pg_temp.cx('nobody')::uuid; res record; v_src text;
begin
  perform pg_temp.chk('1.1 the provenance helper, the login pre-flight and the provisioning RPC exist',
    to_regprocedure('wfo.fn_assert_login_provenance(uuid,text)') is not null and to_regprocedure('wfo.fn_can_provision_employee_login()') is not null
    and to_regprocedure('wfo.fn_provision_employee(jsonb)') is not null);
  perform pg_temp.chk('1.2 the provenance helper is postgres-only (no EXECUTE for anon, authenticated or service_role)',
    not has_function_privilege('anon', 'wfo.fn_assert_login_provenance(uuid,text)', 'EXECUTE')
    and not has_function_privilege('authenticated', 'wfo.fn_assert_login_provenance(uuid,text)', 'EXECUTE')
    and not has_function_privilege('service_role', 'wfo.fn_assert_login_provenance(uuid,text)', 'EXECUTE'));
  perform pg_temp.chk('1.3 the pre-flight and the RPC are callable by authenticated only',
    has_function_privilege('authenticated', 'wfo.fn_can_provision_employee_login()', 'EXECUTE') and has_function_privilege('authenticated', 'wfo.fn_provision_employee(jsonb)', 'EXECUTE')
    and not has_function_privilege('anon', 'wfo.fn_can_provision_employee_login()', 'EXECUTE') and not has_function_privilege('service_role', 'wfo.fn_provision_employee(jsonb)', 'EXECUTE'));
  select p.prosrc into v_src from pg_proc p where p.oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure;
  perform pg_temp.chk('1.4 the RPC calls the provenance check, and reads NO numeric user id from the payload (only auth_user_id and employee_id)',
    position('fn_assert_login_provenance' in v_src) > 0 and v_src !~ 'p_payload[^;]*''(app_)?user_id''', 'a payload key named user_id / app_user_id would match');
  select * into res from pg_temp.run(b, 'select to_jsonb(wfo.fn_can_provision_employee_login())');
  perform pg_temp.chk('1.5 the pre-flight is TRUE for organization B''s administrator', res.err is null and res.result = 'true'::jsonb, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(n, 'select to_jsonb(wfo.fn_can_provision_employee_login())');
  perform pg_temp.chk('1.6 ...and FALSE for a login with no organization or privileges', res.err is null and res.result = 'false'::jsonb, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. G1 -- employee + login + membership + role grant, in one call
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; ob bigint := pg_temp.cx('orgB')::bigint; wfo bigint := pg_temp.app('WFO'); v_role bigint := pg_temp.cx('wfoRole')::bigint;
  e1 uuid := pg_temp.mkuser_for('zz-ada@atomic.test', b); res record;
begin
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Ada', 'zz-ada@atomic.test', 'new', e1, jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', v_role))));
  insert into _ctx values ('ada', e1::text);
  perform pg_temp.chk('2.1 a new employee with a stamped login and a role is created', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('2.2 the employee row is keyed by the Auth UUID, in the caller''s organization',
    exists (select 1 from wfo.wfo_employee e where e.organization_id = ob and e.auth_user_id = e1 and e.employee_id = (res.result ->> 'employee_id')::uuid));
  perform pg_temp.chk('2.3 an ACTIVE PRIMARY membership exists for the login',
    exists (select 1 from admin.user_organization uo where uo.auth_user_id = e1 and uo.organization_id = ob and uo.is_primary and uo.status));
  perform pg_temp.chk('2.4 the selected role was granted, and reported',
    exists (select 1 from admin.user_role ur where ur.auth_user_id = e1 and ur.organization_id = ob and ur.role_id = v_role and ur.status) and (res.result ->> 'roles_granted') = '1');
  perform pg_temp.chk('2.5 the result names the Auth UUID (never a numeric id) and the login mode',
    (res.result ->> 'auth_user_id') = e1::text and (res.result ->> 'login_mode') = 'new' and not (res.result ? 'user_id') and not (res.result ? 'app_user_id'), coalesce(res.result::text, ''));
  perform pg_temp.chk('2.6 the PASSWORD_SET_BY_ADMIN audit row was written IN the transaction: actor = the caller''s Auth UUID, request id recorded, no password',
    exists (select 1 from admin.user_activation_event ev join admin.app_user au on au.user_id = ev.app_user_id
             where au.auth_user_id = e1 and ev.event_type = 'PASSWORD_SET_BY_ADMIN'
               and ev.metadata ->> 'actor_auth_user_id' = b::text and ev.metadata ->> 'request_id' = 'req-zz-ada@atomic.test'
               and ev.metadata ->> 'must_change_password' = 'true' and not (ev.metadata ? 'password')));
  perform pg_temp.chk('2.7 exactly one employee exists for that login', (select count(*) from wfo.wfo_employee where auth_user_id = e1) = 1);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. G1 -- rollback at EACH failure point leaves no Auth-linked employee, profile, membership or grant
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; ob bigint := pg_temp.cx('orgB')::bigint; wfo bigint := pg_temp.app('WFO'); v_role bigint := pg_temp.cx('wfoRole')::bigint;
  res record; u uuid; v_before integer; v_all jsonb;
begin
  select count(*) into v_before from wfo.wfo_employee where organization_id = ob;

  -- (a) BEFORE anything is written: a role that cannot be assigned
  u := pg_temp.mkuser_for('zz-fail-a@atomic.test', b);
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Faila', 'zz-fail-a@atomic.test', 'new', u, jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', -1))));
  perform pg_temp.chk('3.1 pre-check failure (unassignable role): refused, and nothing exists for that login', res.err like '42501%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error') || ' / ' || pg_temp.footprint(u));

  -- (b) AFTER the profile and membership were written, at the EMPLOYEE step: an unsupported employment type
  u := pg_temp.mkuser_for('zz-fail-b@atomic.test', b);
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Failb', 'zz-fail-b@atomic.test', 'new', u, jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', v_role)), null, jsonb_build_object('employment_type', 'wizard')));
  perform pg_temp.chk('3.2 employee-step failure (after profile + membership): refused, and profile, membership, role and employee are all gone', res.err like '23514%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error') || ' / ' || pg_temp.footprint(u));

  -- (c) AFTER everything else was written -- profile, membership, employee AND the role grant -- at the CREDENTIAL GATE: give the new login every
  --     administrator role the caller holds, so its access EQUALS the caller's and the strict-dominance rule (240000) must refuse.
  -- REHEARSAL: builds the "equal access" set from each provisioned application's default administrator role; if that set is empty or refused earlier
  --            (e.g. an administrator role coded 'ADMIN'), the message in the detail column says which check refused, and this is a finding.
  select jsonb_agg(jsonb_build_object('application_id', a.application_id, 'role_id', r.role_id)) into v_all
  from admin.organization_application oa
  join admin.application a on a.application_id = oa.application_id
  join admin.role r on r.role_code = a.default_admin_role_code and r.organization_id is null and r.status
  where oa.organization_id = ob and oa.status and a.default_admin_role_code is not null and r.role_code <> 'ADMIN';
  u := pg_temp.mkuser_for('zz-fail-c@atomic.test', b);
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Failc', 'zz-fail-c@atomic.test', 'new', u, coalesce(v_all, '[]')));
  perform pg_temp.chk('3.3 credential-gate failure (last step, access equal to the creator''s): refused with the gate''s message, and EVERYTHING written before it is gone',
    res.err like '42501%cannot create this login%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error') || ' / ' || pg_temp.footprint(u));
  perform pg_temp.chk('3.4 no PASSWORD_SET_BY_ADMIN row survives for any refused login',
    not exists (select 1 from admin.user_activation_event ev join admin.app_user au on au.user_id = ev.app_user_id where au.auth_user_id in (select id from auth.users where email like 'zz-fail-%@atomic.test')));
  perform pg_temp.chk('3.5 the organization gained no employee from any refused call', (select count(*) from wfo.wfo_employee where organization_id = ob) = v_before);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. G2 -- provenance: an identity that was not created for THIS call, by THIS caller, moments ago, is refused; nothing is written
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  a uuid := pg_temp.cx('adminA')::uuid; b uuid := pg_temp.cx('adminB')::uuid; wfo bigint := pg_temp.app('WFO'); v_role bigint := pg_temp.cx('wfoRole')::bigint;
  v_access jsonb := jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', pg_temp.cx('wfoRole')::bigint));
  res record; u uuid; ada uuid := pg_temp.cx('ada')::uuid;
begin
  u := pg_temp.mkuser('zz-prov-1@atomic.test');
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Prov', 'zz-prov-1@atomic.test', 'new', u, v_access));
  perform pg_temp.chk('4.1 an existing Auth user with NO stamp cannot be adopted', res.err like '42501%not created for this request%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error'));

  u := pg_temp.mkuser_for('zz-prov-2@atomic.test', a);
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Prov', 'zz-prov-2@atomic.test', 'new', u, v_access));
  perform pg_temp.chk('4.2 an identity stamped for ANOTHER caller cannot be adopted', res.err like '42501%not created for this request%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error'));

  u := pg_temp.mkuser_for('zz-prov-3@atomic.test', b, 'req-original');
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Prov', 'zz-prov-3@atomic.test', 'new', u, v_access, 'req-different'));
  perform pg_temp.chk('4.3 a request id that does not match the stamp is refused', res.err like '42501%not created for this request%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error'));

  u := pg_temp.mkuser_for('zz-prov-4@atomic.test', b, null, 'password-reset');
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Prov', 'zz-prov-4@atomic.test', 'new', u, v_access));
  perform pg_temp.chk('4.4 a stamp made for another PURPOSE is refused', res.err like '42501%not created for this request%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error'));

  u := pg_temp.mkuser_for('zz-prov-5@atomic.test', b, null, 'employee-login', interval '10 minutes');
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Prov', 'zz-prov-5@atomic.test', 'new', u, v_access));
  perform pg_temp.chk('4.5 an identity created more than 5 minutes ago is refused, even with a correct stamp', res.err like '42501%not created for this request%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error'));

  u := pg_temp.mkuser_usermeta('zz-prov-6@atomic.test', b);
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Prov', 'zz-prov-6@atomic.test', 'new', u, v_access));
  perform pg_temp.chk('4.6 a stamp in USER metadata (which the user controls) never counts: only app_metadata does', res.err like '42501%not created for this request%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error'));

  u := pg_temp.mkuser_for('zz-prov-7@atomic.test', b);
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Prov', 'zz-prov-7@atomic.test', 'new', u, v_access, ''));
  perform pg_temp.chk('4.7 a call with NO request id is refused', res.err like '42501%not created for this request%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error'));

  -- an identity that is already an employee (section 2's Ada), presented again with her still-valid stamp
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Ada', 'zz-ada@atomic.test', 'new', ada, v_access));
  perform pg_temp.chk('4.8 an identity that is already an employee cannot be linked to a second one', res.err is not null and (select count(*) from wfo.wfo_employee where auth_user_id = ada) = 1, coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 5. G3 -- Add Login to an EXISTING employee
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  a uuid := pg_temp.cx('adminA')::uuid; b uuid := pg_temp.cx('adminB')::uuid; n uuid := pg_temp.cx('nobody')::uuid;
  oa bigint := pg_temp.cx('orgA')::bigint; ob bigint := pg_temp.cx('orgB')::bigint; wfo bigint := pg_temp.app('WFO'); v_role bigint := pg_temp.cx('wfoRole')::bigint;
  v_access jsonb := jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', pg_temp.cx('wfoRole')::bigint));
  res record; v_emp uuid; v_no text; v_first text; v_count integer; u uuid; v_all jsonb; v_other uuid; v_term uuid;
begin
  -- an employee created WITHOUT a login
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Nolan', 'zz-add@atomic.test', 'none', null, '[]'));
  perform pg_temp.chk('5.0 an employee without a login exists to add one to', res.err is null and (res.result ->> 'auth_user_id') is null, coalesce(res.err, ''));
  v_emp := (res.result ->> 'employee_id')::uuid; v_no := res.result ->> 'employee_number';
  select count(*) into v_count from wfo.wfo_employee where organization_id = ob;
  u := pg_temp.mkuser_for('zz-add@atomic.test', b);

  select * into res from pg_temp.prov(b, pg_temp.add_payload(v_emp, 'zz-add@atomic.test', u, v_access));
  perform pg_temp.chk('5.1 Add Login succeeds for that employee', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('5.2 it is the SAME employee: same id, same number, and the organization gained NO employee',
    (res.result ->> 'employee_id')::uuid = v_emp and (res.result ->> 'employee_number') = v_no and (select count(*) from wfo.wfo_employee where organization_id = ob) = v_count, coalesce(res.result::text, ''));
  perform pg_temp.chk('5.3 the employee is now linked by the Auth UUID, and its other data is untouched',
    exists (select 1 from wfo.wfo_employee e where e.employee_id = v_emp and e.auth_user_id = u and e.first_name = 'Nolan' and e.employee_number = v_no and e.work_email = 'zz-add@atomic.test'));
  perform pg_temp.chk('5.4 an ACTIVE PRIMARY membership, the role grant and the audit row exist',
    exists (select 1 from admin.user_organization uo where uo.auth_user_id = u and uo.organization_id = ob and uo.is_primary and uo.status)
    and exists (select 1 from admin.user_role ur where ur.auth_user_id = u and ur.organization_id = ob and ur.role_id = v_role and ur.status) and (res.result ->> 'roles_granted') = '1'
    and exists (select 1 from admin.user_activation_event ev join admin.app_user au on au.user_id = ev.app_user_id where au.auth_user_id = u and ev.event_type = 'PASSWORD_SET_BY_ADMIN'));
  perform pg_temp.chk('5.5 the login mode is reported as add', (res.result ->> 'login_mode') = 'add');

  -- a second Add Login for the same employee
  u := pg_temp.mkuser_for('zz-add2@atomic.test', b);
  select * into res from pg_temp.prov(b, pg_temp.add_payload(v_emp, 'zz-add2@atomic.test', u, v_access));
  perform pg_temp.chk('5.6 an employee that already has a login cannot be given another, and the second identity leaves nothing behind', res.err like '23505%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error'));

  -- ACTIVE-ORGANIZATION ISOLATION: an employee of organization A, targeted by organization B's administrator
  select * into res from pg_temp.prov(a, pg_temp.emp_payload('Alba', 'zz-alba@atomic.test', 'none', null, '[]'));
  v_other := (res.result ->> 'employee_id')::uuid;
  u := pg_temp.mkuser_for('zz-alba@atomic.test', b);
  select * into res from pg_temp.prov(b, pg_temp.add_payload(v_other, 'zz-alba@atomic.test', u, v_access));
  perform pg_temp.chk('5.7 another organization''s employee is not found: refused, the employee gained no login, and nothing exists for the identity',
    res.err like 'P0002%' and pg_temp.footprint(u) = '0/0/0/0' and (select auth_user_id from wfo.wfo_employee where employee_id = v_other) is null, coalesce(res.err, 'no error'));

  -- a terminated employee
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Terri', 'zz-term@atomic.test', 'none', null, '[]'));
  v_term := (res.result ->> 'employee_id')::uuid;
  -- REHEARSAL: seeded directly; if a trigger forbids the status change, seed it through the termination path this copy provides.
  update wfo.wfo_employee set employment_status = 'terminated' where employee_id = v_term;
  u := pg_temp.mkuser_for('zz-term@atomic.test', b);
  select * into res from pg_temp.prov(b, pg_temp.add_payload(v_term, 'zz-term@atomic.test', u, v_access));
  perform pg_temp.chk('5.8 a terminated employee cannot be given a login', res.err like '23514%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error'));

  select * into res from pg_temp.prov(b, jsonb_build_object('login', jsonb_build_object('mode', 'add', 'auth_user_id', u, 'login_email', 'zz-term@atomic.test', 'request_id', 'req-zz-term@atomic.test'), 'access', '[]'::jsonb));
  perform pg_temp.chk('5.9 Add Login without an employee id is refused', res.err like '23514%', coalesce(res.err, 'no error'));

  select * into res from pg_temp.prov(n, pg_temp.add_payload(v_emp, 'zz-add@atomic.test', pg_temp.mkuser_for('zz-nb@atomic.test', n), '[]'));
  perform pg_temp.chk('5.10 a login with no organization or Workforce authority cannot add one', res.err ~ '^(28000|42501)', coalesce(res.err, 'no error'));

  -- an application the organization was never given
  u := pg_temp.mkuser_for('zz-add-app@atomic.test', b);
  select * into res from pg_temp.prov(b, pg_temp.add_payload(v_term, 'zz-add-app@atomic.test', u,
    jsonb_build_array(jsonb_build_object('application_id', pg_temp.app('DRUTHI'), 'role_id', (select min(role_id) from admin.role)))));
  perform pg_temp.chk('5.11 an application the organization was not given cannot be assigned through Add Login', res.err like '42501%' and pg_temp.footprint(u) = '0/0/0/0', coalesce(res.err, 'no error'));

  -- the credential gate applies to Add Login too: equal access is refused, and the employee is left exactly as it was
  select jsonb_agg(jsonb_build_object('application_id', ap.application_id, 'role_id', r.role_id)) into v_all
  from admin.organization_application oa2
  join admin.application ap on ap.application_id = oa2.application_id
  join admin.role r on r.role_code = ap.default_admin_role_code and r.organization_id is null and r.status
  where oa2.organization_id = ob and oa2.status and ap.default_admin_role_code is not null and r.role_code <> 'ADMIN';
  select * into res from pg_temp.prov(b, pg_temp.emp_payload('Gina', 'zz-gate@atomic.test', 'none', null, '[]'));
  v_other := (res.result ->> 'employee_id')::uuid;
  u := pg_temp.mkuser_for('zz-gate@atomic.test', b);
  select * into res from pg_temp.prov(b, pg_temp.add_payload(v_other, 'zz-gate@atomic.test', u, coalesce(v_all, '[]')));
  perform pg_temp.chk('5.12 equal access is refused by the credential gate; the employee still has no login and nothing exists for the identity',
    res.err like '42501%cannot create this login%' and pg_temp.footprint(u) = '0/0/0/0' and (select auth_user_id from wfo.wfo_employee where employee_id = v_other) is null, coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 6. NO DUPLICATE EMPLOYEE; ACTIVE-ORGANIZATION ISOLATION
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare b uuid := pg_temp.cx('adminB')::uuid; oa bigint := pg_temp.cx('orgA')::bigint; ob bigint := pg_temp.cx('orgB')::bigint; res record;
begin
  perform pg_temp.chk('6.1 Add Login did not duplicate the employee: exactly one record per work email created in this suite',
    not exists (select 1 from wfo.wfo_employee where work_email like 'zz-%@atomic.test' group by organization_id, work_email having count(*) > 1));
  perform pg_temp.chk('6.2 no two employees of one organization share an Auth UUID',
    not exists (select 1 from wfo.wfo_employee where auth_user_id is not null and organization_id in (oa, ob) group by organization_id, auth_user_id having count(*) > 1));
  select * into res from pg_temp.run(b, format('select jsonb_build_object(''own'', (select count(*) from wfo.wfo_employee where organization_id = %s), ''other'', (select count(*) from wfo.wfo_employee where organization_id = %s))', ob, oa));
  perform pg_temp.chk('6.3 organization B''s administrator sees B''s employees and none of A''s, including after Add Login', res.err is null and (res.result ->> 'own')::int >= 1 and (res.result ->> 'other')::int = 0, coalesce(res.result::text, res.err));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
