-- Druthion One -- behaviour suite for organization onboarding, Workforce employee provisioning and
-- request provisioning (migrations 20260930230000 -> 240000 -> 250000).
--
-- ⚠️ NEVER EXECUTED. Written against the migrations' source, not against a database: no SQL has been applied
--    anywhere, and this file has only been syntax-checked (pglast). Expect the FIRST rehearsal run to teach us
--    things about live data this file guessed at (marked "REHEARSAL:" below). A failing check here is a finding to
--    triage, not necessarily a defect in the migration -- but NONE may be deleted to make a run green.
--
-- WHERE TO RUN: a RESTORED COPY of live DruthionOne (not a migration-replay branch: the migration ledger is
-- unreliable, so a replay does not reproduce live), AFTER 230000, 240000, 250000, 260000 and 270000 have been applied to it.
--
-- ⚠️ 270000 (provenance): wfo.fn_provision_employee mode 'new' now REFUSES an Auth user that the provision-employee Edge Function
--    did not stamp for this caller and request. Every 'new' call below therefore mints its identity with pg_temp.mkuser_for(),
--    which stamps app_metadata.provisioning exactly as the Edge Function does. employee_payload() carries the matching request_id.
--    The provenance and Add Login behaviour themselves are proven in employee_login_atomicity_270000_test.sql.
-- Never against production. It creates real rows -- organizations, auth.users rows, memberships, roles -- and
-- ROLLS EVERYTHING BACK at the end; a copy, not the live database, is where "briefly writes real rows" is acceptable.
--
--   psql "$REHEARSAL_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/onboarding_provisioning_test.sql
--
-- HOW A CALLER IS SIMULATED. Each call goes through pg_temp.run(): it sets request.jwt.claims (so auth.uid() is that
-- login) and `role authenticated`, exactly what PostgREST does, runs one statement, and returns its jsonb result OR
-- the error -- caught in a subtransaction, so a refused call also proves it left nothing behind. Seeding and
-- counting are done as postgres, outside run().
--
-- COVERAGE (numbers match the requirement list):
--   1  organization with only the mandatory Administration Hub        7  employee WITH a login (+ atomic failure)
--   2  organization with several applications                         8  employee WITHOUT a login (employee only)
--   3  first administrator receives ORG_ADMIN, primary membership,    9  existing user converts, no second Auth user
--      employee                                                       10  organization isolation (data, apps, roles)
--   4  each application's configured admin role + its interfaces      11  request provisioning: success, rollback at the
--   5  application switching (only provisioned apps; routes exist)       membership / role / employee steps, employee
--   6  retry creates nothing twice                                       with and without a login, primary membership
--   12 catalogue tables stay platform-admin-only for a DTS_CORE_ADMIN holder; primary-membership trigger

begin;

create temporary table _t   (name text, passed boolean, detail text) on commit drop;
create temporary table _ctx (k text primary key, v text)            on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;

create function pg_temp.cx(p_k text) returns text language sql as $$ select v from _ctx where k = p_k $$;
create function pg_temp.app(p_code text) returns bigint language sql as $$ select application_id from admin.application where application_code = p_code $$;

-- A live Auth identity (same email, not banned or deleted). Rolled back with everything else.
create function pg_temp.mkuser(p_email text) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now());
  return v;
end $$;

-- A live Auth identity STAMPED the way the provision-employee Edge Function stamps one (270000): created for THIS caller and request.
create function pg_temp.mkuser_for(p_email text, p_caller uuid) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_app_meta_data)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now(),
          jsonb_build_object('must_change_password', true, 'provisioning',
            jsonb_build_object('purpose', 'employee-login', 'caller', p_caller::text, 'request_id', 'req-' || lower(p_email), 'created_at', now())));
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

-- Geography is REQUIRED by admin.fn_complete_organization_setup ("Country, state, and city are required.", 20260930250000) -- this helper
-- originally omitted it entirely (a pre-existing gap, not introduced by this run); any active city, and its own state/country, will do.
create function pg_temp.geo() returns table(country_id bigint, state_id bigint, city_id bigint) language sql as $$
  select s.country_id, s.state_id, c.city_id from admin.city c join admin.state s on s.state_id = c.state_id
  where c.status = true and s.status = true order by c.city_id limit 1
$$;

create function pg_temp.setup_payload(p_code text, p_apps bigint[], p_admin uuid, p_email text) returns jsonb language sql as $$
  select jsonb_build_object(
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'Onboarding Test ' || p_code,
                                       'type', 'OPERATING_ENTITY', 'country_id', g.country_id, 'state_id', g.state_id, 'city_id', g.city_id,
                                       'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
    'application_ids', to_jsonb(p_apps),
    'admin', jsonb_build_object('auth_user_id', p_admin, 'login_email', p_email, 'invitation_email', p_email, 'request_id', 'req-' || lower(p_email),
                                'display_name', 'Admin ' || p_code, 'first_name', 'Admin', 'last_name', p_code,
      'employee', jsonb_build_object('first_name', 'Admin', 'last_name', p_code, 'work_email', p_email, 'title', 'Organization Administrator',
                                     'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))
  from pg_temp.geo() g
$$;

create function pg_temp.employee_payload(p_first text, p_email text, p_mode text, p_auth uuid, p_access jsonb, p_extra jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object(
    'employee', jsonb_build_object('first_name', p_first, 'last_name', 'Tester', 'work_email', p_email, 'employment_type', 'employee',
                                   'employment_status', 'active', 'hire_date', current_date) || p_extra,
    'login', jsonb_build_object('mode', p_mode, 'auth_user_id', p_auth, 'login_email', p_email, 'request_id', 'req-' || lower(p_email)),
    'access', p_access)
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES: a platform administrator to act as, and three fresh logins.
-- REHEARSAL: the platform administrator is discovered, not named -- any confirmed administrator on the copy will do.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_admin uuid; v_wfo bigint := pg_temp.app('WFO');
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  perform pg_temp.chk('0.2 the applications the suite needs exist (ROOT, MFIN, WFO)',
    pg_temp.app('ROOT') is not null and pg_temp.app('MFIN') is not null and v_wfo is not null);
  insert into _ctx values ('platform', v_admin::text),
    ('adminA', pg_temp.mkuser_for('zz-orga-admin@onboarding.test', v_admin)::text),
    ('adminB', pg_temp.mkuser_for('zz-orgb-admin@onboarding.test', v_admin)::text);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. ORGANIZATION WITH ONLY THE MANDATORY ADMINISTRATION HUB (requirement 1)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare res record; v_org bigint; v_root bigint := pg_temp.app('ROOT');
begin
  select * into res from pg_temp.run(pg_temp.cx('platform')::uuid,
    format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZOB-A', '{}', pg_temp.cx('adminA')::uuid, 'zz-orga-admin@onboarding.test')));
  perform pg_temp.chk('1.1 setup with NO extra applications succeeds', res.err is null, coalesce(res.err, ''));
  v_org := (res.result ->> 'organization_id')::bigint;
  insert into _ctx values ('orgA', v_org::text);
  perform pg_temp.chk('1.2 exactly one application is provisioned, and it is the Administration Hub',
    (select count(*) from admin.organization_application oa where oa.organization_id = v_org and oa.status) = 1
    and exists (select 1 from admin.organization_application oa where oa.organization_id = v_org and oa.application_id = v_root and oa.status));
  perform pg_temp.chk('1.3 the result reports the hub with its administrator role granted',
    jsonb_array_length(res.result -> 'applications') = 1 and res.result -> 'applications' -> 0 ->> 'application_code' = 'ROOT'
    and (res.result -> 'applications' -> 0 ->> 'admin_role_granted') = 'true', coalesce(res.result -> 'applications' ->> 0, ''));
  perform pg_temp.chk('1.4 the organization sits under the provider', (select o.parent_organization_id from admin.organization o where o.organization_id = v_org) = admin.fn_provider_organization_id());
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. ORGANIZATION WITH SEVERAL APPLICATIONS (requirement 2)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare res record; v_org bigint;
begin
  select * into res from pg_temp.run(pg_temp.cx('platform')::uuid,
    format('select admin.fn_complete_organization_setup(%L::jsonb)',
      pg_temp.setup_payload('ZZOB-B', array[pg_temp.app('MFIN'), pg_temp.app('WFO')], pg_temp.cx('adminB')::uuid, 'zz-orgb-admin@onboarding.test')));
  perform pg_temp.chk('2.1 setup with MFIN and WFO succeeds', res.err is null, coalesce(res.err, ''));
  v_org := (res.result ->> 'organization_id')::bigint;
  insert into _ctx values ('orgB', v_org::text), ('setupB', res.result::text);
  perform pg_temp.chk('2.2 the hub plus both selected applications are provisioned (3 active)',
    (select count(*) from admin.organization_application oa where oa.organization_id = v_org and oa.status) = 3
    and (select count(distinct oa.application_id) from admin.organization_application oa
          where oa.organization_id = v_org and oa.status and oa.application_id in (pg_temp.app('ROOT'), pg_temp.app('MFIN'), pg_temp.app('WFO'))) = 3);
  perform pg_temp.chk('2.3 an application that was not selected (any other) is NOT provisioned',
    not exists (select 1 from admin.organization_application oa where oa.organization_id = v_org and oa.status
                 and oa.application_id not in (pg_temp.app('ROOT'), pg_temp.app('MFIN'), pg_temp.app('WFO'))));
  perform pg_temp.chk('2.4 no reported application failed to receive its configured administrator role',
    not exists (select 1 from jsonb_array_elements(res.result -> 'applications') e where e ->> 'admin_role_granted' = 'false'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. THE FIRST ADMINISTRATOR: ORG_ADMIN, ACTIVE PRIMARY MEMBERSHIP, EMPLOYEE (requirement 3)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare a uuid := pg_temp.cx('adminA')::uuid; o bigint := pg_temp.cx('orgA')::bigint;
begin
  perform pg_temp.chk('3.1 ORG_ADMIN is granted automatically',
    exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
             where ur.auth_user_id = a and ur.organization_id = o and ur.status and r.role_code = 'ORG_ADMIN' and r.organization_id is null));
  perform pg_temp.chk('3.2 exactly one ACTIVE PRIMARY membership, keyed by the Auth UUID',
    (select count(*) from admin.user_organization uo where uo.auth_user_id = a and uo.is_primary and uo.status) = 1
    and exists (select 1 from admin.user_organization uo where uo.auth_user_id = a and uo.organization_id = o and uo.is_primary and uo.status));
  perform pg_temp.chk('3.3 the compatibility profile carries the same Auth UUID and the organization',
    exists (select 1 from admin.app_user au where au.auth_user_id = a and au.organization_id = o and au.status));
  perform pg_temp.chk('3.4 exactly one Workforce employee, keyed by the Auth UUID, with a system-assigned number',
    (select count(*) from wfo.wfo_employee e where e.organization_id = o and e.auth_user_id = a) = 1
    and exists (select 1 from wfo.wfo_employee e where e.organization_id = o and e.auth_user_id = a and e.employee_number ~ '^EMP-[0-9]+$'));
  perform pg_temp.chk('3.5 no password or credential is stored on the employee or profile rows',
    not exists (select 1 from information_schema.columns c where c.table_schema in ('wfo', 'admin') and c.table_name in ('wfo_employee', 'app_user')
                 and c.column_name ~* 'password_hash|encrypted_password|passwd|plaintext|secret'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. EACH APPLICATION'S CONFIGURED ADMIN ROLE, WITH ITS FULL INTERFACE SET (requirement 4)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; ob bigint := pg_temp.cx('orgB')::bigint;
  a uuid := pg_temp.cx('adminA')::uuid; oa bigint := pg_temp.cx('orgA')::bigint;
  v_app record; v_missing integer; v_seen integer;
begin
  for v_app in select ap.application_id, ap.application_code, ap.default_admin_role_code from admin.application ap
                where ap.application_code in ('ROOT', 'MFIN', 'WFO') loop
    perform pg_temp.chk('4.1 ' || v_app.application_code || ': a configured administrator role exists (resolved from configuration, not hard-coded)',
      v_app.default_admin_role_code is not null);
    perform pg_temp.chk('4.2 ' || v_app.application_code || ': the administrator holds ' || coalesce(v_app.default_admin_role_code, '?'),
      exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
               where ur.auth_user_id = b and ur.organization_id = ob and ur.status and r.role_code = v_app.default_admin_role_code and r.organization_id is null));
    -- every ALLOW grant the role carries in this application is effective for the administrator: nothing is left un-materialized.
    -- admin.fn_effective_interface_privileges NEVER returns the literal FULL_ACCESS privilege_id -- a FULL_ACCESS grant is expanded into
    -- its four CREATE/READ/UPDATE/DELETE privilege ids there (20260930230000/280000), so a grant must be checked the same way here, or
    -- every FULL_ACCESS row (typically most of an ORG_ADMIN template) reads as "missing" while the administrator's real, effective access
    -- is actually complete.
    select count(*) into v_missing
    from admin.role_interface_privilege rip
    join admin.role r on r.role_id = rip.role_id and r.role_code = v_app.default_admin_role_code and r.organization_id is null
    join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.application_id = v_app.application_id and ai.status
    join admin.privilege p on p.privilege_id = rip.privilege_id
    cross join lateral (
      select p.privilege_id where p.privilege_code <> 'FULL_ACCESS'
      union all
      select cp.privilege_id from admin.privilege cp where p.privilege_code = 'FULL_ACCESS' and cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
    ) expanded(privilege_id)
    where rip.status and rip.effect = 'ALLOW'
      and not exists (select 1 from admin.fn_effective_interface_privileges(b, ob) e where e.interface_id = rip.interface_id and e.privilege_id = expanded.privilege_id);
    select count(*) into v_seen
    from admin.fn_effective_interface_privileges(b, ob) e join admin.application_interface ai on ai.interface_id = e.interface_id
    where ai.application_id = v_app.application_id;
    perform pg_temp.chk('4.3 ' || v_app.application_code || ': the administrator holds the role''s FULL interface set (' || v_seen || ' effective, ' || v_missing || ' missing)',
      v_missing = 0 and v_seen > 0);
  end loop;
  perform pg_temp.chk('4.4 the hub-only organization''s administrator has NO effective interface in MFIN or WFO',
    not exists (select 1 from admin.fn_effective_interface_privileges(a, oa) e join admin.application_interface ai on ai.interface_id = e.interface_id
                 where ai.application_id in (pg_temp.app('MFIN'), pg_temp.app('WFO'))));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 5. APPLICATION SWITCHING (requirement 5): only provisioned applications, each with a configured route
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare res record; v_code text; b uuid := pg_temp.cx('adminB')::uuid; a uuid := pg_temp.cx('adminA')::uuid;
begin
  select * into res from pg_temp.run(b, format('select to_jsonb(1) from (select admin.fn_switch_organization(%s)) s', pg_temp.cx('orgB')));
  perform pg_temp.chk('5.1 the administrator can select the new organization', res.err is null, coalesce(res.err, ''));
  foreach v_code in array array['ROOT', 'MFIN', 'WFO'] loop
    select * into res from pg_temp.run(b, format('select to_jsonb(1) from (select admin.fn_switch_application(%s)) s', pg_temp.app(v_code)));
    perform pg_temp.chk('5.2 switching to ' || v_code || ' succeeds', res.err is null, coalesce(res.err, ''));
    perform pg_temp.chk('5.3 ' || v_code || ' has a configured route to land on',
      exists (select 1 from admin.application ap where ap.application_code = v_code and nullif(btrim(ap.route), '') is not null));
  end loop;
  select * into res from pg_temp.run(a, format('select to_jsonb(1) from (select admin.fn_switch_organization(%s)) s', pg_temp.cx('orgA')));
  select * into res from pg_temp.run(a, format('select to_jsonb(1) from (select admin.fn_switch_application(%s)) s', pg_temp.app('MFIN')));
  perform pg_temp.chk('5.4 an application the organization was NOT given cannot be switched to', res.err is not null, coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 6. RETRY CREATES NOTHING TWICE (requirement 6)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; ob bigint := pg_temp.cx('orgB')::bigint;
  before_counts text; after_counts text; res record;
  -- %L throughout, not %s: %s renders a NULL argument as an EMPTY STRING (not the literal NULL), which breaks `column = <empty>` syntax
  -- outright rather than comparing against NULL. ob/b are read from _ctx and are NOT guaranteed non-null here -- this snapshot is a
  -- before/after diff precisely so a failure upstream still gets compared as "nothing changed" instead of erroring.
  counts text := $q$select concat_ws('/',
      (select count(*) from admin.user_role where auth_user_id = %L and organization_id = %L),
      (select count(*) from admin.user_organization where auth_user_id = %L),
      (select count(*) from admin.organization_application where organization_id = %L),
      (select count(*) from wfo.wfo_employee where organization_id = %L),
      (select count(*) from admin.app_user where auth_user_id = %L),
      (select count(*) from admin.access_change_audit where organization_id = %L),
      (select count(*) from admin.organization where organization_code = 'ZZOB-B'))$q$;
begin
  execute format(counts, b, ob, b, ob, ob, b, ob) into before_counts;
  select * into res from pg_temp.run(pg_temp.cx('platform')::uuid,
    format('select admin.fn_complete_organization_setup(%L::jsonb)',
      pg_temp.setup_payload('ZZOB-B', array[pg_temp.app('MFIN'), pg_temp.app('WFO')], b, 'zz-orgb-admin@onboarding.test')));
  perform pg_temp.chk('6.1 repeating the same setup succeeds and is recognised as a resume', res.err is null and (res.result ->> 'resumed') = 'true', coalesce(res.err, ''));
  perform pg_temp.chk('6.2 it resolves to the SAME organization and employee', (res.result ->> 'organization_id')::bigint = ob
    and (res.result ->> 'employee_id') = (pg_temp.cx('setupB')::jsonb ->> 'employee_id'));
  execute format(counts, b, ob, b, ob, ob, b, ob) into after_counts;
  perform pg_temp.chk('6.3 no role, membership, application, employee, profile, audit row or organization was added (' || before_counts || ' -> ' || after_counts || ')',
    before_counts = after_counts);
  select * into res from pg_temp.run(pg_temp.cx('platform')::uuid,
    format('select admin.fn_complete_organization_setup(%L::jsonb)',
      pg_temp.setup_payload('ZZOB-B', '{}', pg_temp.mkuser('zz-someone-else@onboarding.test'), 'zz-someone-else@onboarding.test')));
  perform pg_temp.chk('6.4 the same organization code with a DIFFERENT administrator is refused as a duplicate, not resumed', res.err is not null, coalesce(res.err, 'no error'));
  execute format(counts, b, ob, b, ob, ob, b, ob) into after_counts;
  perform pg_temp.chk('6.5 and that refusal changed nothing', before_counts = after_counts);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 7. EMPLOYEE WITH A LOGIN (requirement 7) -- the new Auth user is minted by the Edge Function; here, by pg_temp.mkuser
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; ob bigint := pg_temp.cx('orgB')::bigint; wfo bigint := pg_temp.app('WFO');
  e1 uuid := pg_temp.mkuser_for('zz-emp-login@onboarding.test', b); e2 uuid := pg_temp.mkuser_for('zz-emp-rollback@onboarding.test', b);
  v_role bigint; res record; v_before integer;
begin
  -- REHEARSAL: prefers a role that is not an administrator template; falls back to the WFO administrator.
  select r.role_id into v_role from admin.role r
   join admin.role_application ra on ra.role_id = r.role_id and ra.application_id = wfo and ra.status
   join admin.organization_role oro on oro.organization_id = ob and oro.role_id = r.role_id and oro.status
   where r.status and r.role_code <> 'ADMIN' and (r.organization_id is null or r.organization_id = ob)
   order by (r.role_code like '%ADMIN'), r.role_id limit 1;
  perform pg_temp.chk('7.0 a WFO role is enabled for the organization to assign', v_role is not null);
  insert into _ctx values ('wfoRole', v_role::text);

  select * into res from pg_temp.run(b, format('select wfo.fn_provision_employee(%L::jsonb)',
    pg_temp.employee_payload('Withlogin', 'zz-emp-login@onboarding.test', 'new', e1, jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', v_role)))));
  perform pg_temp.chk('7.1 provisioning an employee with a new login succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('7.2 the employee row is keyed by the Auth UUID in the caller''s organization',
    exists (select 1 from wfo.wfo_employee e where e.organization_id = ob and e.auth_user_id = e1 and e.employee_id = (res.result ->> 'employee_id')::uuid));
  perform pg_temp.chk('7.3 an ACTIVE PRIMARY membership exists for the new login',
    exists (select 1 from admin.user_organization uo where uo.auth_user_id = e1 and uo.organization_id = ob and uo.is_primary and uo.status));
  perform pg_temp.chk('7.4 the selected role was granted (and reported)',
    exists (select 1 from admin.user_role ur where ur.auth_user_id = e1 and ur.organization_id = ob and ur.role_id = v_role and ur.status) and (res.result ->> 'roles_granted') = '1');
  perform pg_temp.chk('7.5 the compatibility profile carries the Auth UUID', exists (select 1 from admin.app_user au where au.auth_user_id = e1 and au.organization_id = ob));

  -- ATOMIC FAILURE: a role that cannot be assigned refuses the whole call BEFORE anything is written.
  select count(*) into v_before from wfo.wfo_employee where organization_id = ob;
  select * into res from pg_temp.run(b, format('select wfo.fn_provision_employee(%L::jsonb)',
    pg_temp.employee_payload('Rollback', 'zz-emp-rollback@onboarding.test', 'new', e2, jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', -1)))));
  perform pg_temp.chk('7.6 a role that cannot be assigned refuses the call', res.err is not null, coalesce(res.err, 'no error'));
  perform pg_temp.chk('7.7 and leaves no employee, profile, membership or role behind for that login',
    (select count(*) from wfo.wfo_employee where organization_id = ob) = v_before
    and not exists (select 1 from admin.app_user where auth_user_id = e2)
    and not exists (select 1 from admin.user_organization where auth_user_id = e2)
    and not exists (select 1 from admin.user_role where auth_user_id = e2));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 8. EMPLOYEE WITHOUT A LOGIN (requirement 8): the employee row and nothing else
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; ob bigint := pg_temp.cx('orgB')::bigint; wfo bigint := pg_temp.app('WFO');
  res record; ur_before integer; uo_before integer; au_before integer; emp_before integer; v_emp uuid;
begin
  select count(*) into ur_before from admin.user_role;
  select count(*) into uo_before from admin.user_organization;
  select count(*) into au_before from admin.app_user;
  select count(*) into emp_before from wfo.wfo_employee where organization_id = ob;

  select * into res from pg_temp.run(b, format('select wfo.fn_provision_employee(%L::jsonb)',
    pg_temp.employee_payload('Nologin', 'zz-emp-nologin@onboarding.test', 'none', null, '[]')));
  perform pg_temp.chk('8.1 provisioning an employee without a login succeeds', res.err is null and (res.result ->> 'login_mode') = 'none', coalesce(res.err, ''));
  v_emp := (res.result ->> 'employee_id')::uuid;
  insert into _ctx values ('nologinEmployee', v_emp::text);
  perform pg_temp.chk('8.2 exactly one employee was added, with auth_user_id NULL',
    (select count(*) from wfo.wfo_employee where organization_id = ob) = emp_before + 1
    and exists (select 1 from wfo.wfo_employee e where e.employee_id = v_emp and e.auth_user_id is null and e.app_user_id is null));
  perform pg_temp.chk('8.3 no profile, membership, role or grant was created',
    (select count(*) from admin.user_role) = ur_before and (select count(*) from admin.user_organization) = uo_before and (select count(*) from admin.app_user) = au_before);

  select * into res from pg_temp.run(b, format('select wfo.fn_provision_employee(%L::jsonb)',
    pg_temp.employee_payload('Nologinroles', 'zz-emp-nologin2@onboarding.test', 'none', null,
      jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', pg_temp.cx('wfoRole')::bigint)))));
  perform pg_temp.chk('8.4 roles WITHOUT a login are refused', res.err like '23514%', coalesce(res.err, 'no error'));
  perform pg_temp.chk('8.5 and no employee was created by that refused call', (select count(*) from wfo.wfo_employee where organization_id = ob) = emp_before + 1);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 9. EXISTING USER CONVERTS TO EMPLOYEE (requirement 9): the Auth UUID is retained, no second Auth user exists
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; a uuid := pg_temp.cx('adminA')::uuid; ob bigint := pg_temp.cx('orgB')::bigint;
  c uuid := pg_temp.mkuser('zz-convert@onboarding.test'); res record; v_auth_before integer; v_au_before integer;
begin
  -- the existing login: an active member of organization B with a profile, and no employee record
  perform admin.fn_create_login_profile(c, ob, 'zz-convert@onboarding.test', null, null, 'Convert Me', 'Convert', 'Me', null, 'ACTIVE');
  select count(*) into v_auth_before from auth.users;
  select count(*) into v_au_before from admin.app_user;

  select * into res from pg_temp.run(b, 'select coalesce(jsonb_agg(auth_user_id), ''[]''::jsonb) from wfo.fn_eligible_logins_for_employee(null)');
  perform pg_temp.chk('9.1 "Available Users to Convert" lists the member with no employee record', res.err is null and res.result ? c::text, coalesce(res.err, ''));
  perform pg_temp.chk('9.2 it does not list organization A''s administrator, nor anyone who is already an employee',
    not (res.result ? a::text) and not (res.result ? pg_temp.cx('adminB')));

  select * into res from pg_temp.run(b, format('select wfo.fn_provision_employee(%L::jsonb)',
    pg_temp.employee_payload('Convert', 'zz-convert@onboarding.test', 'existing', c,
      jsonb_build_array(jsonb_build_object('application_id', pg_temp.app('WFO'), 'role_id', pg_temp.cx('wfoRole')::bigint)))));
  perform pg_temp.chk('9.3 converting the existing login succeeds and grants the selected role in the same call',
    res.err is null and (res.result ->> 'login_mode') = 'existing' and (res.result ->> 'roles_granted') = '1', coalesce(res.err, ''));
  perform pg_temp.chk('9.4 the employee carries the EXISTING Auth UUID',
    exists (select 1 from wfo.wfo_employee e where e.organization_id = ob and e.auth_user_id = c));
  perform pg_temp.chk('9.5 NO second Auth user and NO second profile were created',
    (select count(*) from auth.users) = v_auth_before and (select count(*) from admin.app_user) = v_au_before
    and (select count(*) from admin.app_user where auth_user_id = c) = 1);
  select * into res from pg_temp.run(b, format('select wfo.fn_provision_employee(%L::jsonb)', pg_temp.employee_payload('Convert', 'zz-convert@onboarding.test', 'existing', c, '[]')));
  perform pg_temp.chk('9.6 converting the same login twice is refused', res.err like '23505%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(b, format('select wfo.fn_provision_employee(%L::jsonb)', pg_temp.employee_payload('Foreign', 'zz-orga-admin@onboarding.test', 'existing', a, '[]')));
  perform pg_temp.chk('9.7 a login that belongs to ANOTHER organization cannot be converted here', res.err like '42501%', coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 10. ORGANIZATION ISOLATION (requirement 10)
-- REHEARSAL: 10.1-10.3 depend on RLS scoping that this suite has not seen run; investigate before doubting the check.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; a uuid := pg_temp.cx('adminA')::uuid;
  oa bigint := pg_temp.cx('orgA')::bigint; ob bigint := pg_temp.cx('orgB')::bigint; wfo bigint := pg_temp.app('WFO');
  res record; v_dept uuid; v_role_a bigint; v_before integer;
begin
  select * into res from pg_temp.run(b, format('select jsonb_build_object(''own'', (select count(*) from wfo.wfo_employee where organization_id = %s), ''other'', (select count(*) from wfo.wfo_employee where organization_id = %s))', ob, oa));
  perform pg_temp.chk('10.1 organization B''s administrator sees B''s employees and none of A''s', res.err is null and (res.result ->> 'own')::int >= 1 and (res.result ->> 'other')::int = 0, coalesce(res.result::text, res.err));
  select * into res from pg_temp.run(b, format('select jsonb_build_object(''apps'', (select count(*) from admin.organization_application where organization_id = %s), ''roles'', (select count(*) from admin.user_role where organization_id = %s), ''users'', (select count(*) from admin.app_user where auth_user_id = %L))', oa, oa, a));
  perform pg_temp.chk('10.2 nor A''s applications, role assignments or users', res.err is null and (res.result ->> 'apps')::int = 0 and (res.result ->> 'roles')::int = 0 and (res.result ->> 'users')::int = 0, coalesce(res.result::text, res.err));

  select * into res from pg_temp.run(b, format('select wfo.fn_provision_employee(%L::jsonb)',
    pg_temp.employee_payload('Wrongapp', 'zz-wrongapp@onboarding.test', 'new', pg_temp.mkuser_for('zz-wrongapp@onboarding.test', b),
      jsonb_build_array(jsonb_build_object('application_id', pg_temp.app('DRUTHI'), 'role_id', (select min(role_id) from admin.role))))));
  perform pg_temp.chk('10.3 an application the organization was not given cannot be assigned', res.err like '42501%', coalesce(res.err, 'no error'));

  select * into res from pg_temp.run(a, format('select wfo.fn_provision_employee(%L::jsonb)', pg_temp.employee_payload('Noaccess', 'zz-noaccess@onboarding.test', 'none', null, '[]')));
  perform pg_temp.chk('10.4 an administrator with no Workforce access at all cannot create employees', res.err like '42501%', coalesce(res.err, 'no error'));

  -- Organization A (section 1) deliberately has ONLY the mandatory administration hub -- WFO was never provisioned to it, and
  -- admin.role's trg_protect_role_scope correctly refuses a role scoped to an (organization, application) pair that isn't. This section's
  -- own point is role/department ISOLATION across organizations, not which application the demo role uses, so provision WFO to A here.
  insert into admin.organization_application (organization_id, application_id, status, is_default, provisioned_at, provisioned_by, created_by, updated_by)
  values (oa, wfo, true, false, now(), pg_temp.cx('platform')::uuid, pg_temp.cx('platform')::uuid, pg_temp.cx('platform')::uuid);

  -- a department and a role that belong to organization A
  insert into wfo.wfo_department (organization_id, department_code, department_name, status) values (oa, 'ZZ-DEPT-A', 'A Only', true) returning department_id into v_dept;
  insert into admin.role (role_code, role_name, organization_id, application_id, status) values ('ZZ_A_ONLY', 'A Only Role', oa, wfo, true) returning role_id into v_role_a;
  insert into admin.role_application (role_id, application_id, status) values (v_role_a, wfo, true);
  insert into admin.organization_role (organization_id, role_id, status) values (oa, v_role_a, true);
  select count(*) into v_before from wfo.wfo_employee where organization_id = ob;

  select * into res from pg_temp.run(b, format('select wfo.fn_provision_employee(%L::jsonb)',
    pg_temp.employee_payload('Wrongdept', 'zz-wrongdept@onboarding.test', 'none', null, '[]', jsonb_build_object('department_id', v_dept))));
  perform pg_temp.chk('10.5 another organization''s department cannot be attached to an employee', res.err is not null, coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(b, format('select wfo.fn_provision_employee(%L::jsonb)',
    pg_temp.employee_payload('Wrongrole', 'zz-wrongrole@onboarding.test', 'new', pg_temp.mkuser_for('zz-wrongrole@onboarding.test', b),
      jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', v_role_a)))));
  perform pg_temp.chk('10.6 another organization''s role cannot be assigned', res.err like '42501%', coalesce(res.err, 'no error'));
  perform pg_temp.chk('10.7 and neither refused call created an employee', (select count(*) from wfo.wfo_employee where organization_id = ob) = v_before);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 11. REQUEST PROVISIONING: Auth user first, then ONE transaction
-- REHEARSAL: the requests are inserted directly as 'Approved'; if a workflow trigger forbids that, walk them through
-- Submitted -> Approved instead. requesting_employee_id and the assignment table are assumed to exist as the function reads them.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  p uuid := pg_temp.cx('platform')::uuid; b uuid := pg_temp.cx('adminB')::uuid; ob bigint := pg_temp.cx('orgB')::bigint;
  v_role bigint := pg_temp.cx('wfoRole')::bigint; v_requester bigint; res record;
  r1 uuid := pg_temp.mkuser('zz-req-ok@onboarding.test');     q1 bigint;
  r2 uuid := pg_temp.mkuser('zz-req-emp@onboarding.test');    q2 bigint;
  r3 uuid := pg_temp.mkuser('zz-req-bad-emp@onboarding.test'); q3 bigint;
  r4 uuid := pg_temp.mkuser('zz-req-bad-id@onboarding.test');  q4 bigint;
  r5 uuid := pg_temp.mkuser('zz-req-bad-role@onboarding.test'); q5 bigint; v_dead_role bigint;
  v_linked_employee uuid;
begin
  select au.user_id into v_requester from admin.app_user au where au.auth_user_id = p;
  select e.employee_id into v_linked_employee from wfo.wfo_employee e where e.organization_id = ob and e.auth_user_id = pg_temp.cx('adminB')::uuid;

  -- an INACTIVE role, enabled for the organization: its grant must not silently vanish
  insert into admin.role (role_code, role_name, organization_id, application_id, status) values ('ZZ_DEAD', 'Dead Role', ob, pg_temp.app('WFO'), false) returning role_id into v_dead_role;
  insert into admin.role_application (role_id, application_id, status) values (v_dead_role, pg_temp.app('WFO'), true);
  insert into admin.organization_role (organization_id, role_id, status) values (ob, v_dead_role, true);

  insert into admin.user_creation_request (requested_organization_id, requested_role_id, first_name, last_name, display_name, personal_email, work_email, requested_by_user_id, status, requesting_employee_id)
  values (ob, v_role, 'Req', 'Ok',   'Req Ok',   'zz-req-ok@onboarding.test',      'zz-req-ok@onboarding.test',      v_requester, 'Approved', null) returning user_creation_request_id into q1;
  insert into admin.user_creation_request (requested_organization_id, requested_role_id, first_name, last_name, display_name, personal_email, work_email, requested_by_user_id, status, requesting_employee_id)
  values (ob, v_role, 'Req', 'Emp',  'Req Emp',  'zz-req-emp@onboarding.test',     'zz-req-emp@onboarding.test',     v_requester, 'Approved', pg_temp.cx('nologinEmployee')::uuid) returning user_creation_request_id into q2;
  insert into admin.user_creation_request (requested_organization_id, requested_role_id, first_name, last_name, display_name, personal_email, work_email, requested_by_user_id, status, requesting_employee_id)
  values (ob, v_role, 'Req', 'BadE', 'Req BadE', 'zz-req-bad-emp@onboarding.test', 'zz-req-bad-emp@onboarding.test', v_requester, 'Approved', v_linked_employee) returning user_creation_request_id into q3;
  insert into admin.user_creation_request (requested_organization_id, requested_role_id, first_name, last_name, display_name, personal_email, work_email, requested_by_user_id, status, requesting_employee_id)
  values (ob, v_role, 'Req', 'BadI', 'Req BadI', 'zz-req-other-email@onboarding.test', 'zz-req-other-email@onboarding.test', v_requester, 'Approved', null) returning user_creation_request_id into q4;
  insert into admin.user_creation_request (requested_organization_id, requested_role_id, first_name, last_name, display_name, personal_email, work_email, requested_by_user_id, status, requesting_employee_id)
  values (ob, v_dead_role, 'Req', 'BadR', 'Req BadR', 'zz-req-bad-role@onboarding.test', 'zz-req-bad-role@onboarding.test', v_requester, 'Approved', null) returning user_creation_request_id into q5;

  select * into res from pg_temp.run(p, format('select admin.fn_provision_app_user_from_request(%s)', q1));
  perform pg_temp.chk('11.1 the retired one-argument form refuses and says why', res.err like '0A000%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(b, format('select admin.fn_provision_app_user_from_request(%s, %L)', q1, r1));
  perform pg_temp.chk('11.2 only a confirmed System Administrator may provision from a request', res.err like '42501%', coalesce(res.err, 'no error'));

  -- success, no employee
  select * into res from pg_temp.run(p, format('select admin.fn_provision_app_user_from_request(%s, %L)', q1, r1));
  perform pg_temp.chk('11.3 provisioning an approved request succeeds', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('11.4 profile carries the Auth UUID and the requested organization',
    exists (select 1 from admin.app_user au where au.auth_user_id = r1 and au.organization_id = ob));
  perform pg_temp.chk('11.5 exactly one ACTIVE PRIMARY membership, in the requested organization',
    (select count(*) from admin.user_organization uo where uo.auth_user_id = r1) = 1
    and exists (select 1 from admin.user_organization uo where uo.auth_user_id = r1 and uo.organization_id = ob and uo.is_primary and uo.status));
  perform pg_temp.chk('11.6 the requested role is granted', exists (select 1 from admin.user_role ur where ur.auth_user_id = r1 and ur.organization_id = ob and ur.role_id = v_role and ur.status));
  perform pg_temp.chk('11.7 the request is Provisioned and points at the profile',
    exists (select 1 from admin.user_creation_request q join admin.app_user au on au.user_id = q.created_app_user_id
             where q.user_creation_request_id = q1 and q.status = 'Provisioned' and au.auth_user_id = r1));
  perform pg_temp.chk('11.8 WITHOUT a requesting employee, no employee row is created (a request carries no hire data)',
    (res.result ->> 'employee_linked') = 'false' and not exists (select 1 from wfo.wfo_employee e where e.auth_user_id = r1));

  -- success, WITH an employee
  select * into res from pg_temp.run(p, format('select admin.fn_provision_app_user_from_request(%s, %L)', q2, r2));
  perform pg_temp.chk('11.9 a request WITH a requesting employee links that employee to the new Auth UUID',
    res.err is null and (res.result ->> 'employee_linked') = 'true'
    and exists (select 1 from wfo.wfo_employee e where e.employee_id = pg_temp.cx('nologinEmployee')::uuid and e.auth_user_id = r2), coalesce(res.err, ''));

  -- failure at the EMPLOYEE step (last step): everything before it must be rolled back with it
  select * into res from pg_temp.run(p, format('select admin.fn_provision_app_user_from_request(%s, %L)', q3, r3));
  perform pg_temp.chk('11.10 employee step fails (employee already has a login) -> the whole call is refused', res.err is not null, coalesce(res.err, 'no error'));
  perform pg_temp.chk('11.11 ...and no profile, membership or role survives, and the request is still Approved',
    not exists (select 1 from admin.app_user where auth_user_id = r3) and not exists (select 1 from admin.user_organization where auth_user_id = r3)
    and not exists (select 1 from admin.user_role where auth_user_id = r3)
    and (select status from admin.user_creation_request where user_creation_request_id = q3) = 'Approved');

  -- failure at the MEMBERSHIP/profile step: the Auth identity is not the one for the request's login email
  select * into res from pg_temp.run(p, format('select admin.fn_provision_app_user_from_request(%s, %L)', q4, r4));
  perform pg_temp.chk('11.12 an Auth identity that does not match the request''s login email is refused', res.err is not null, coalesce(res.err, 'no error'));
  perform pg_temp.chk('11.13 ...leaving no profile or membership', not exists (select 1 from admin.app_user where auth_user_id = r4) and not exists (select 1 from admin.user_organization where auth_user_id = r4)
    and (select status from admin.user_creation_request where user_creation_request_id = q4) = 'Approved');

  -- failure at the ROLE step: an inactive role cannot be granted
  select * into res from pg_temp.run(p, format('select admin.fn_provision_app_user_from_request(%s, %L)', q5, r5));
  perform pg_temp.chk('11.14 a role that cannot be granted fails the whole provisioning', res.err is not null, coalesce(res.err, 'no error'));
  perform pg_temp.chk('11.15 ...leaving no profile, membership or partial grant',
    not exists (select 1 from admin.app_user where auth_user_id = r5) and not exists (select 1 from admin.user_organization where auth_user_id = r5)
    and not exists (select 1 from admin.user_role where auth_user_id = r5)
    and (select status from admin.user_creation_request where user_creation_request_id = q5) = 'Approved');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 12. CATALOGUE STAYS PLATFORM-ADMIN-ONLY; PRIMARY-MEMBERSHIP CONSISTENCY
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare b uuid := pg_temp.cx('adminB')::uuid; res record;
begin
  -- the tenant administrator holds DTS_CORE_ADMIN (it exposes catalogue screens) but must not be able to WRITE the catalogue
  perform pg_temp.chk('12.1 the tenant administrator holds DTS_CORE_ADMIN',
    exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id where ur.auth_user_id = b and r.role_code = 'DTS_CORE_ADMIN' and ur.status));
  select * into res from pg_temp.run(b, $q$insert into admin.privilege (privilege_code, privilege_name, status) values ('ZZ_TEST', 'Zz Test', true) returning to_jsonb(privilege_id)$q$);
  perform pg_temp.chk('12.2 inserting a privilege is refused for the tenant administrator', res.err is not null, coalesce(res.err, 'no error'));
  perform pg_temp.chk('12.3 and no such privilege exists', not exists (select 1 from admin.privilege where privilege_code = 'ZZ_TEST'));
  select * into res from pg_temp.run(b, $q$update admin.application set application_name = application_name returning to_jsonb(application_id)$q$);
  perform pg_temp.chk('12.4 updating the application catalogue affects no row (refused, or filtered out by row-level security)', res.err is not null or res.result is null, coalesce(res.err, res.result::text));

  -- An app_user with an organization_id and no primary membership must be refused when the deferred constraint is checked.
  -- REHEARSAL: the column list mirrors what admin.fn_create_login_profile inserts; adjust if the live table demands more.
  begin
    execute 'set constraints all immediate';   -- runs every deferred check queued by sections 1-11: all must pass
    perform pg_temp.chk('12.5 every deferred primary-membership check queued by the tests above passes', true);
  exception when others then
    perform pg_temp.chk('12.5 every deferred primary-membership check queued by the tests above passes', false, sqlerrm);
  end;
  begin
    insert into admin.app_user (user_id, user_code, auth_user_id, organization_id, email, display_name, status, account_state)
    overriding system value
    values (nextval(pg_get_serial_sequence('admin.app_user', 'user_id')), 'ZZORPHAN', pg_temp.mkuser('zz-orphan@onboarding.test'),
            pg_temp.cx('orgB')::bigint, 'zz-orphan@onboarding.test', 'Orphan', true, 'ACTIVE');
    perform pg_temp.chk('12.6 an app user with an organization and NO primary membership is refused (trg_validate_app_user_primary_organization)', false, 'the insert was accepted');
  exception when others then
    perform pg_temp.chk('12.6 an app user with an organization and NO primary membership is refused (trg_validate_app_user_primary_organization)', true, sqlerrm);
  end;
  execute 'set constraints all deferred';
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 230000 REGRESSION: the trg_validate_user_organization_primary drain. A live run of 20260930230000 failed with Postgres 55006 ("cannot
-- ALTER TABLE ... because it has pending trigger events") because the auth_user_id backfill UPDATE on admin.user_organization queues this
-- DEFERRABLE INITIALLY DEFERRED constraint trigger's events, and the very next statement then tightened that same column. The fix drains
-- the queue immediately after the backfill with `set constraints trg_validate_user_organization_primary immediate` -- a SQL test file
-- cannot read the migration's .sql source off a hosted database to check statement ORDER directly, so this proves the two things that
-- order actually has to produce: (a) the trigger itself is untouched -- still present, still DEFERRABLE INITIALLY DEFERRED, so the fix
-- drained the queue rather than disabling or weakening it; (b) the column it was guarding is genuinely NOT NULL, which 55006 would have
-- made impossible had the drain run in the wrong place or not at all -- every check in sections 1-12 above already depended on that.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_tg record;
begin
  select tgdeferrable, tginitdeferred, tgenabled into v_tg
  from pg_trigger where tgname = 'trg_validate_user_organization_primary' and tgrelid = 'admin.user_organization'::regclass;
  perform pg_temp.chk('230000-REG.1 trg_validate_user_organization_primary still exists, DEFERRABLE, and INITIALLY DEFERRED (the fix drains it once per transaction; it does not disable or weaken it)',
    found and v_tg.tgdeferrable and v_tg.tginitdeferred and v_tg.tgenabled = 'O', coalesce(v_tg::text, 'trigger not found'));

  perform pg_temp.chk('230000-REG.2 admin.user_organization.auth_user_id is NOT NULL (impossible under 55006 unless the drain ran before the ALTER)',
    not exists (
      select 1 from information_schema.columns
      where table_schema = 'admin' and table_name = 'user_organization' and column_name = 'auth_user_id' and is_nullable = 'YES'
    ));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
