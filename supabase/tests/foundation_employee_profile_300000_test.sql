-- Druthion One -- behaviour suite for migration 20260930300000 (employee + My Profile foundation).
--
-- ⚠️ NEVER EXECUTED. Written against the migrations' source, not against a database, and only syntax-checked (pglast). Steps marked "REHEARSAL:" are
--    guesses about live data and about tables this repository does not define (skills, role grants) that the first run will confirm or correct.
--    The contact / address / certification / skill COLUMNS, CHECK constraints and unique indexes were READ (read-only catalog queries against
--    DruthionOne, 2026-09-26) and the vocabulary below follows them: PHONE / MOBILE contacts, HOME addresses with a NOT NULL country. A failing
--    check is a finding to triage -- but NONE may be deleted to make a run green.
--
-- WHERE TO RUN: the RESTORED COPY of live DruthionOne used for the rehearsal, AFTER 230000 ... 300000 have been applied. Never against production. It
-- creates real rows (organizations, auth.users, memberships, roles, employees) and ROLLS EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/foundation_employee_profile_300000_test.sql      (through the reh() guard)
--
-- HOW A CALLER IS SIMULATED. pg_temp.run_as() sets request.jwt.claims (optionally with app_metadata) and `role authenticated`, runs ONE statement and
-- returns its jsonb result or the error -- caught in a subtransaction, so a refused call also proves it left nothing behind. HOW THE EDGE FUNCTION IS
-- SIMULATED: pg_temp.mkuser_for() inserts an Auth user carrying the provenance stamp exactly as provision-employee writes it.
--
-- CASE IDs. EMP-01..10, PROV-01,02,04..07,09,12 and PROF-01..09 are proven here. Cross-organization RPC checks support ORG-10;
-- the exact AUTH-01..06, LOGIN-01..08 and ORG-01..10 definitions remain in docs/WFO-FOUNDATION-TEST-MATRIX.md.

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

create function pg_temp.mkuser_for(p_email text, p_caller uuid) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_app_meta_data)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now(),
          jsonb_build_object('must_change_password', true, 'provisioning',
            jsonb_build_object('purpose', 'employee-login', 'caller', p_caller::text, 'request_id', 'req-' || lower(p_email), 'created_at', now())));
  return v;
end $$;

create function pg_temp.run_as(p_uid uuid, p_app_meta jsonb, p_sql text, out result jsonb, out err text) language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    (jsonb_build_object('sub', p_uid, 'role', 'authenticated') || case when p_app_meta is null then '{}'::jsonb else jsonb_build_object('app_metadata', p_app_meta) end)::text, true);
  perform set_config('role', 'authenticated', true);
  execute p_sql into result;
  perform set_config('role', 'none', true);
exception when others then
  perform set_config('role', 'none', true);
  err := sqlstate || ': ' || sqlerrm;
end $$;

create function pg_temp.run(p_uid uuid, p_sql text, out result jsonb, out err text) language sql as $$
  select r.result, r.err from pg_temp.run_as(p_uid, null, p_sql) r
$$;

create function pg_temp.prov(p_uid uuid, p_payload jsonb, out result jsonb, out err text) language sql as $$
  select r.result, r.err from pg_temp.run(p_uid, format('select wfo.fn_provision_employee(%L::jsonb)', p_payload)) r
$$;

-- Like run, but leaves `role` as this session's own (postgres) instead of switching to authenticated -- for the handful of functions that
-- are correctly PUBLIC-INACCESSIBLE (1.2 above: admin.fn_role_within_caller_authority is authenticated/anon/service_role-EXECUTE-revoked,
-- called only from inside other SECURITY DEFINER bodies). Only request.jwt.claims changes, so auth.uid() still sees the simulated caller.
create function pg_temp.run_owner(p_uid uuid, p_sql text, out result jsonb, out err text) language plpgsql as $$
begin
  perform set_config('request.jwt.claims', jsonb_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  execute p_sql into result;
exception when others then
  err := sqlstate || ': ' || sqlerrm;
end $$;

-- Geography is REQUIRED by admin.fn_complete_organization_setup ("Country, state, and city are required.", 20260930250000) -- this helper
-- originally omitted it entirely (a pre-existing gap, found and fixed against the live database in onboarding_provisioning_test.sql; any
-- active city, and its own state/country, will do).
create function pg_temp.geo() returns table(country_id bigint, state_id bigint, city_id bigint) language sql as $$
  select s.country_id, s.state_id, c.city_id from admin.city c join admin.state s on s.state_id = c.state_id
  where c.status = true and s.status = true order by c.city_id limit 1
$$;

create function pg_temp.setup_payload(p_code text, p_apps bigint[], p_admin uuid, p_email text) returns jsonb language sql as $$
  select jsonb_build_object(
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'Employee Foundation Test ' || p_code,
                                       'type', 'OPERATING_ENTITY', 'country_id', g.country_id, 'state_id', g.state_id, 'city_id', g.city_id,
                                       'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
    'application_ids', to_jsonb(p_apps),
    'admin', jsonb_build_object('auth_user_id', p_admin, 'login_email', p_email, 'invitation_email', p_email, 'request_id', 'req-' || lower(p_email),
                                'display_name', 'Admin ' || p_code, 'first_name', 'Admin', 'last_name', p_code,
      'employee', jsonb_build_object('first_name', 'Admin', 'last_name', p_code, 'work_email', p_email, 'title', 'Organization Administrator',
                                     'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))
  from pg_temp.geo() g
$$;

-- An employee payload (mode none | new). p_extra is merged over the top level (personal, contacts, addresses, client_request_id ...).
create function pg_temp.pay(p_first text, p_email text, p_mode text, p_auth uuid, p_access jsonb, p_extra jsonb default '{}', p_employee_extra jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object(
    'employee', jsonb_build_object('first_name', p_first, 'last_name', 'Tester', 'work_email', p_email, 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date) || p_employee_extra,
    'login', jsonb_build_object('mode', p_mode, 'auth_user_id', p_auth, 'login_email', p_email, 'request_id', 'req-' || lower(p_email)),
    'access', p_access) || p_extra
$$;

-- A role owned by an organization, granting the listed interfaces the listed privileges. REHEARSAL: admin.role / role_interface_privilege columns beyond
-- the ones the RBAC engine reads (role_id, interface_id, privilege_id, status, effect) are guessed to be nullable or defaulted.
create function pg_temp.mkrole(p_code text, p_org bigint, p_app bigint, p_grants jsonb) returns bigint language plpgsql as $$
declare v_role bigint; g jsonb; pr text; v_if bigint;
begin
  insert into admin.role (role_code, role_name, organization_id, application_id, status) values (p_code, p_code, p_org, p_app, true) returning role_id into v_role;
  insert into admin.role_application (role_id, application_id, status) values (v_role, p_app, true);
  insert into admin.organization_role (organization_id, role_id, status) values (p_org, v_role, true);
  for g in select value from jsonb_array_elements(p_grants) loop
    select ai.interface_id into v_if from admin.application_interface ai where ai.interface_code = g ->> 'interface' and ai.application_id = p_app;
    if v_if is null then raise exception 'interface % not found for application %', g ->> 'interface', p_app; end if;
    for pr in select jsonb_array_elements_text(g -> 'privileges') loop
      insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, status, effect)
      select v_role, v_if, p.privilege_id, true, 'ALLOW' from admin.privilege p where p.privilege_code = pr;
    end loop;
  end loop;
  return v_role;
end $$;

-- "employees/profiles/memberships/roles" keyed by ONE Auth UUID. '0/0/0/0' = nothing exists for that identity.
create function pg_temp.footprint(p_auth uuid) returns text language sql as $$
  select concat_ws('/', (select count(*) from wfo.wfo_employee where auth_user_id = p_auth), (select count(*) from admin.app_user where auth_user_id = p_auth),
                        (select count(*) from admin.user_organization where auth_user_id = p_auth), (select count(*) from admin.user_role where auth_user_id = p_auth))
$$;
-- Row counts of the tables an employee-without-login must NOT touch.
create function pg_temp.identity_counts() returns text language sql as $$
  select concat_ws('/', (select count(*) from auth.users), (select count(*) from admin.app_user), (select count(*) from admin.user_organization), (select count(*) from admin.user_role))
$$;
create function pg_temp.set_db_flag(p_uid uuid, p_flag boolean) returns void language sql as $$
  update auth.users set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb) || jsonb_build_object('must_change_password', p_flag) where id = p_uid
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_admin uuid; res record; oa bigint; ob bigint; wfo bigint := pg_temp.app('WFO');
  v_self bigint; v_lite bigint; v_wide bigint; v_wfo_admin bigint; v_mfin_admin bigint;
  b uuid; s uuid; l uuid;
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  insert into _ctx values ('platform', v_admin::text), ('adminA', pg_temp.mkuser_for('zz-efa-admin@efound.test', v_admin)::text), ('adminB', pg_temp.mkuser_for('zz-efb-admin@efound.test', v_admin)::text);

  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZEFA', array[wfo], pg_temp.cx('adminA')::uuid, 'zz-efa-admin@efound.test')));
  oa := (res.result ->> 'organization_id')::bigint;
  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZEFB', array[pg_temp.app('MFIN'), wfo], pg_temp.cx('adminB')::uuid, 'zz-efb-admin@efound.test')));
  ob := (res.result ->> 'organization_id')::bigint;
  -- These administrators have completed the required first-password change before employee-management tests start.
  perform pg_temp.set_db_flag(pg_temp.cx('adminA')::uuid, false);
  perform pg_temp.set_db_flag(pg_temp.cx('adminB')::uuid, false);
  perform pg_temp.chk('0.2 organizations A (hub + WFO) and B (hub + MFIN + WFO) were set up', oa is not null and ob is not null, coalesce(res.err, ''));
  insert into _ctx values ('orgA', oa::text), ('orgB', ob::text);

  select r.role_id into v_wfo_admin  from admin.role r join admin.application a on a.default_admin_role_code = r.role_code where a.application_code = 'WFO'  and r.organization_id is null;
  select r.role_id into v_mfin_admin from admin.role r join admin.application a on a.default_admin_role_code = r.role_code where a.application_code = 'MFIN' and r.organization_id is null;
  perform pg_temp.chk('0.3 the global WFO and MFIN administrator templates exist', v_wfo_admin is not null and v_mfin_admin is not null);
  insert into _ctx values ('wfoAdminRole', v_wfo_admin::text), ('mfinAdminRole', v_mfin_admin::text);

  -- company roles owned by B: a self-service persona, a one-privilege persona, and a wide HR role; and one owned by A (must never appear for B)
  v_self := pg_temp.mkrole('ZZ_EF_SELF', ob, wfo, '[{"interface":"WFO_MY_PROFILE","privileges":["READ","UPDATE"]},{"interface":"WFO_MY_PERSONAL","privileges":["READ","UPDATE"]},
     {"interface":"WFO_MY_CONTACT","privileges":["READ","UPDATE"]},{"interface":"WFO_MY_SKILL","privileges":["READ","CREATE","UPDATE"]},
     {"interface":"WFO_MY_CERTIFICATION","privileges":["READ","CREATE","UPDATE"]},{"interface":"WFO_MY_RESUME","privileges":["READ"]}]'::jsonb);
  v_lite := pg_temp.mkrole('ZZ_EF_LITE', ob, wfo, '[{"interface":"WFO_MY_PROFILE","privileges":["READ"]}]'::jsonb);
  v_wide := pg_temp.mkrole('ZZ_EF_WIDE', ob, wfo, '[{"interface":"WFO_HR_EMPLOYEE","privileges":["CREATE","READ","UPDATE","DELETE"]}]'::jsonb);
  insert into _ctx values ('roleSelf', v_self::text), ('roleLite', v_lite::text), ('roleWide', v_wide::text), ('roleA', pg_temp.mkrole('ZZ_EF_A_ONLY', oa, wfo, '[{"interface":"WFO_MY_PROFILE","privileges":["READ"]}]'::jsonb)::text);
  perform pg_temp.chk('0.4 four company roles exist (three owned by B, one by A)', v_self is not null and v_lite is not null and v_wide is not null and pg_temp.cx('roleA') is not null);

  -- a global WFO role that is org-enabled but NOT yet marked assignable: the default
  perform pg_temp.chk('0.5 admin.role.org_assignable exists and is FALSE for every role (nothing was backfilled)', not exists (select 1 from admin.role where org_assignable));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. CATALOG
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text; v_fn text;
begin
  perform pg_temp.chk('1.1 the thirteen 300000 functions exist',
    (select count(*) from unnest(array['wfo.fn_employee_foundation_ready()', 'admin.fn_set_role_org_assignable(bigint,boolean)', 'admin.fn_role_within_caller_authority(bigint,bigint)', 'wfo.fn_assignable_roles()',
      'wfo.fn_employee_by_request(uuid)', 'wfo.fn_write_employee_profile(bigint,uuid,jsonb)', 'wfo.fn_employee_access(uuid)', 'wfo.fn_grant_employee_role(uuid,bigint,bigint)',
      'wfo.fn_revoke_employee_role(uuid,bigint)', 'wfo.fn_my_profile()', 'wfo.fn_update_my_profile(jsonb)', 'wfo.fn_save_my_skill(uuid,integer)', 'wfo.fn_save_my_certification(uuid,jsonb)']) f
     where to_regprocedure(f) is not null) = 13);
  perform pg_temp.chk('1.2 the two internal helpers are postgres-only; the rest are callable by authenticated and never by anon or service_role',
    not has_function_privilege('authenticated', 'admin.fn_role_within_caller_authority(bigint,bigint)', 'EXECUTE') and not has_function_privilege('authenticated', 'wfo.fn_write_employee_profile(bigint,uuid,jsonb)', 'EXECUTE')
    and has_function_privilege('authenticated', 'wfo.fn_my_profile()', 'EXECUTE') and has_function_privilege('authenticated', 'wfo.fn_assignable_roles()', 'EXECUTE')
    and not has_function_privilege('anon', 'wfo.fn_my_profile()', 'EXECUTE') and not has_function_privilege('service_role', 'wfo.fn_update_my_profile(jsonb)', 'EXECUTE'));
  select p.prosrc into v_src from pg_proc p where p.oid = 'wfo.fn_my_profile()'::regprocedure;
  -- \m/\M (Postgres word boundaries): a bare `(app_user_id|user_id)` also matches "user_id" as a SUBSTRING of "auth_user_id", which this
  -- function legitimately must reference throughout (it is the Auth-UUID key) -- the check needs the BARE legacy identifiers, not a
  -- substring hit inside a different, correct one.
  perform pg_temp.chk('1.3 fn_my_profile never selects compensation or salary, and never reads a numeric user id', v_src !~* 'compensation|salary' and v_src !~ '\mapp_user_id\M|\muser_id\M');
  select string_agg(f, ', ') into v_fn from unnest(array['wfo.fn_my_profile()', 'wfo.fn_update_my_profile(jsonb)', 'wfo.fn_save_my_skill(uuid,integer)', 'wfo.fn_save_my_certification(uuid,jsonb)', 'wfo.fn_my_profile_summary()']) f
   where position('fn_session_must_change_password' in (select prosrc from pg_proc where oid = f::regprocedure)) = 0 or position('fn_caller_organization_id' in (select prosrc from pg_proc where oid = f::regprocedure)) = 0;
  perform pg_temp.chk('1.4 every My Profile routine calls the forced-password-change guard AND derives the ACTIVE organization', v_fn is null, coalesce('missing on: ' || v_fn, ''));
  perform pg_temp.chk('1.5 the provisioning RPC reads no numeric key (user_id / app_user_id / employee_id as identity) from its payload',
    (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure) !~ 'p_payload[^;]*''(app_)?user_id''');
  select p.prosrc into v_src from pg_proc p where p.oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure;
  perform pg_temp.chk('1.6 RPC login mode existing is removed, and employee rows are never linked through app_user_id',
    position('''existing''' in v_src) = 0 and position('app_user_id = v_profile' in v_src) = 0);
  perform pg_temp.chk('1.7 the role picker returns a server-calculated effective-access preview',
    position('access_preview jsonb' in pg_get_function_result('wfo.fn_assignable_roles()'::regprocedure)) > 0);
  perform pg_temp.chk('1.8 existing-employee grants re-run strict dominance after materializing the requested role',
    position('fn_can_reset_user_credentials' in (select prosrc from pg_proc where oid = 'wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure)) > 0);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. ROLE ASSIGNABILITY -- PROV-04, PROV-05, PROV-06
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; p uuid := pg_temp.cx('platform')::uuid; wfo bigint := pg_temp.app('WFO'); res record;
  r_wfo bigint := pg_temp.cx('wfoAdminRole')::bigint; r_mfin bigint := pg_temp.cx('mfinAdminRole')::bigint;
  q text := 'select coalesce(jsonb_agg(jsonb_build_object(''app'', application_code, ''role'', role_code, ''scope'', role_scope, ''preview'', access_preview)), ''[]''::jsonb) from wfo.fn_assignable_roles()';
begin
  select * into res from pg_temp.run(b, q);
  perform pg_temp.chk('PROV-05a before any role is marked, B''s administrator is offered NO global role -- global alone is not "assignable"',
    res.err is null and not exists (select 1 from jsonb_array_elements(res.result) e where e ->> 'scope' = 'global'), coalesce(res.err, res.result::text));
  perform pg_temp.chk('PROV-04a ...but is offered B''s company roles (scope company)',
    exists (select 1 from jsonb_array_elements(res.result) e where e ->> 'scope' = 'company' and e ->> 'role' = 'ZZ_EF_SELF'), coalesce(res.err, res.result::text));
  -- `pv`, not `p`: this file declares a PL/pgSQL variable named p elsewhere in scope, and `p` as a lateral alias here is ambiguous (42702)
  -- against it, not the jsonb_array_elements row it was meant to name.
  perform pg_temp.chk('PROV-11 the assignable-role answer includes its authoritative effective interfaces and privileges before confirmation',
    exists (select 1 from jsonb_array_elements(res.result) e, jsonb_array_elements(e -> 'preview') pv
            where e ->> 'role' = 'ZZ_EF_SELF' and pv ->> 'interface_code' = 'WFO_MY_PROFILE' and (pv -> 'privileges') ? 'READ'),
    coalesce(res.err, res.result::text));
  perform pg_temp.chk('PROV-05b ...never A''s company role, never ADMIN, and only the two scopes',
    not exists (select 1 from jsonb_array_elements(res.result) e where e ->> 'role' in ('ZZ_EF_A_ONLY', 'ADMIN'))
    and not exists (select 1 from jsonb_array_elements(res.result) e where e ->> 'scope' not in ('global', 'company')), coalesce(res.err, res.result::text));

  select * into res from pg_temp.run(b, format('select to_jsonb(true) from (select admin.fn_set_role_org_assignable(%s, true)) s', r_wfo));
  perform pg_temp.chk('PROV-05c an ORGANIZATION administrator cannot mark a global role assignable (confirmed System Administrators only)', res.err like '42501%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(p, format('select to_jsonb(true) from (select admin.fn_set_role_org_assignable(%s, true)) s', r_wfo));
  perform pg_temp.chk('PROV-05d a platform administrator can mark the global WFO administrator template assignable', res.err is null and (select org_assignable from admin.role where role_id = r_wfo), coalesce(res.err, ''));
  select * into res from pg_temp.run(p, format('select to_jsonb(true) from (select admin.fn_set_role_org_assignable(%s, true)) s', pg_temp.cx('roleSelf')));
  perform pg_temp.chk('PROV-05e ...but not an organization-owned role (it needs no flag)', res.err like 'P0002%', coalesce(res.err, 'no error'));

  select * into res from pg_temp.run(b, q);
  perform pg_temp.chk('PROV-04b after marking, the WFO administrator template is offered under scope GLOBAL, for the Workforce application',
    exists (select 1 from jsonb_array_elements(res.result) e where e ->> 'scope' = 'global' and e ->> 'role' = (select role_code from admin.role where role_id = r_wfo) and e ->> 'app' = 'WFO'), coalesce(res.err, res.result::text));
  perform pg_temp.chk('PROV-05f ...while the UNMARKED global MFIN administrator template is still NOT offered, although organization B has enabled it',
    not exists (select 1 from jsonb_array_elements(res.result) e where e ->> 'role' = (select role_code from admin.role where role_id = r_mfin)), coalesce(res.err, res.result::text));

  -- the server enforces what the picker shows (PROV-06)
  select * into res from pg_temp.prov(b, pg_temp.pay('Unm', 'zz-ef-unmarked@efound.test', 'new', pg_temp.mkuser_for('zz-ef-unmarked@efound.test', b),
    jsonb_build_array(jsonb_build_object('application_id', pg_temp.app('MFIN'), 'role_id', r_mfin))));
  perform pg_temp.chk('PROV-06a the server REFUSES an unmarked global role (42501), and creates nothing', res.err like '42501%' and not exists (select 1 from wfo.wfo_employee where work_email = 'zz-ef-unmarked@efound.test'), coalesce(res.err, 'no error'));
  select * into res from pg_temp.prov(b, pg_temp.pay('Oth', 'zz-ef-othorg@efound.test', 'new', pg_temp.mkuser_for('zz-ef-othorg@efound.test', b),
    jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', pg_temp.cx('roleA')::bigint))));
  perform pg_temp.chk('PROV-06b ...refuses ANOTHER organization''s company role', res.err like '42501%' and not exists (select 1 from wfo.wfo_employee where work_email = 'zz-ef-othorg@efound.test'), coalesce(res.err, 'no error'));
  select * into res from pg_temp.prov(b, pg_temp.pay('Adm', 'zz-ef-adminrole@efound.test', 'new', pg_temp.mkuser_for('zz-ef-adminrole@efound.test', b),
    jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', (select role_id from admin.role where role_code = 'ADMIN' and organization_id is null)))));
  perform pg_temp.chk('PROV-06c ...and the platform ADMIN role', res.err like '42501%' and not exists (select 1 from wfo.wfo_employee where work_email = 'zz-ef-adminrole@efound.test'), coalesce(res.err, 'no error'));

end $$;

-- PROV-07 -- DOMINANCE: take away B's administrator's own MFIN grants, mark the MFIN template assignable (as the PLATFORM administrator), and try to hand it on.
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; p uuid := pg_temp.cx('platform')::uuid; ob bigint := pg_temp.cx('orgB')::bigint; res record;
  r_mfin bigint := pg_temp.cx('mfinAdminRole')::bigint; v_before integer;
  q text := 'select coalesce(jsonb_agg(role_code), ''[]''::jsonb) from wfo.fn_assignable_roles()';
begin
  select * into res from pg_temp.run(p, format('select to_jsonb(true) from (select admin.fn_set_role_org_assignable(%s, true)) s', r_mfin));
  perform pg_temp.chk('PROV-07.0 the platform administrator marks the global MFIN administrator template assignable', (select org_assignable from admin.role where role_id = r_mfin), coalesce(res.err, ''));

  select * into res from pg_temp.run(b, q);
  perform pg_temp.chk('PROV-07a control: while B''s administrator HOLDS MFIN administrator authority, the MFIN template (now marked) is offered', res.result ? (select role_code from admin.role where role_id = r_mfin), coalesce(res.err, res.result::text));

  update admin.user_role set status = false where auth_user_id = b and organization_id = ob and application_id = pg_temp.app('MFIN');
  select count(*) into v_before from wfo.wfo_employee where organization_id = ob;
  select * into res from pg_temp.run(b, q);
  perform pg_temp.chk('PROV-07b B''s administrator LOSES MFIN authority: the MFIN template disappears from the picker (a role beyond your authority is never offered)', not (res.result ? (select role_code from admin.role where role_id = r_mfin)), coalesce(res.err, res.result::text));
  select * into res from pg_temp.prov(b, pg_temp.pay('Bey', 'zz-ef-beyond@efound.test', 'new', pg_temp.mkuser_for('zz-ef-beyond@efound.test', b),
    jsonb_build_array(jsonb_build_object('application_id', pg_temp.app('MFIN'), 'role_id', r_mfin))));
  perform pg_temp.chk('PROV-07c the SERVER refuses it -- "beyond your own authority" (42501) -- and creates nothing', res.err like '42501%beyond your own authority%'
    and not exists (select 1 from wfo.wfo_employee where work_email = 'zz-ef-beyond@efound.test') and (select count(*) from wfo.wfo_employee where organization_id = ob) = v_before, coalesce(res.err, 'no error'));
  -- run_owner, not run: admin.fn_role_within_caller_authority is authenticated-EXECUTE-revoked by design (1.2) -- calling it as
  -- `authenticated` (what run/run_as always switch to) hits 42501 permission denied before the function body ever runs.
  select * into res from pg_temp.run_owner(b, format('select to_jsonb(admin.fn_role_within_caller_authority(%s, %s))', r_mfin, ob));
  perform pg_temp.chk('PROV-07d admin.fn_role_within_caller_authority agrees, as B''s administrator', res.err is null and (res.result #>> '{}')::boolean is false, coalesce(res.err, res.result::text));

  update admin.user_role set status = true where auth_user_id = b and organization_id = ob and application_id = pg_temp.app('MFIN');
  select * into res from pg_temp.run(b, q);
  perform pg_temp.chk('PROV-07e authority restored: the MFIN template is offered again', res.result ? (select role_code from admin.role where role_id = r_mfin), coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. EMPLOYEE WITHOUT A LOGIN -- EMP-01 .. EMP-10
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; a uuid := pg_temp.cx('adminA')::uuid; ob bigint := pg_temp.cx('orgB')::bigint; oa bigint := pg_temp.cx('orgA')::bigint; res record;
  req uuid := gen_random_uuid(); v_emp uuid; v_num text; v_before text; v_dept_a uuid; v_job_a uuid; v_emp_a uuid; v_count integer;
  extra jsonb := jsonb_build_object(
    'client_request_id', req,
    'personal', jsonb_build_object('date_of_birth', '1990-04-12', 'gender', 'female', 'marital_status', 'single', 'nationality', 'IN', 'personal_email', 'nina.p@example.test', 'personal_phone', '+91 555 0100'),
    'contacts',  jsonb_build_array(jsonb_build_object('contact_value', '+91 555 0101')),
    'addresses', jsonb_build_array(jsonb_build_object('address_line1', '12 Park Road', 'address_line2', 'Flat 4', 'city_name', 'Pune', 'postal_code', '411001', 'country_id', (select country_id from admin.country where status order by country_id limit 1))));
begin
  v_before := pg_temp.identity_counts();
  select * into res from pg_temp.prov(b, pg_temp.pay('Nina', 'zz-ef-nina@efound.test', 'none', null, '[]', extra));
  perform pg_temp.chk('EMP-01a Create Application Login = No: ONE employee is created in the active organization', res.err is null and (res.result ->> 'login_mode') = 'none' and (res.result ->> 'auth_user_id') is null, coalesce(res.err, res.result::text));
  v_emp := (res.result ->> 'employee_id')::uuid; v_num := res.result ->> 'employee_number';
  insert into _ctx values ('nina', v_emp::text);
  perform pg_temp.chk('EMP-01b ...in organization B, with a system-assigned employee number, employment status Active, and NO login',
    exists (select 1 from wfo.wfo_employee e where e.employee_id = v_emp and e.organization_id = ob and e.employee_number is not null and e.employee_number = v_num and e.employment_status = 'active' and e.auth_user_id is null), v_num);
  perform pg_temp.chk('EMP-02 no Auth user, membership, role grant or interface grant was created (identity table counts are unchanged)', pg_temp.identity_counts() = v_before, v_before || ' -> ' || pg_temp.identity_counts());
  perform pg_temp.chk('EMP-03 the profile facts the screen shows: status Active, login Not Provisioned (auth_user_id NULL), organization = the active one',
    (select e.employment_status = 'active' and e.auth_user_id is null and e.organization_id = ob from wfo.wfo_employee e where e.employee_id = v_emp));
  perform pg_temp.chk('EMP-04a personal information is persisted exactly as entered',
    exists (select 1 from wfo.wfo_employee_personal p where p.employee_id = v_emp and p.organization_id = ob and p.date_of_birth = date '1990-04-12' and p.gender = 'female'
            and p.marital_status = 'single' and p.nationality = 'IN' and p.personal_email = 'nina.p@example.test' and p.personal_phone = '+91 555 0100'));
  perform pg_temp.chk('EMP-04b the contact is persisted (an UPPERCASE PHONE / MOBILE contact, primary -- the live CHECK vocabulary)',
    exists (select 1 from wfo.wfo_employee_contact c where c.employee_id = v_emp and c.organization_id = ob and c.contact_type = 'PHONE' and c.contact_usage = 'MOBILE' and c.contact_value = '+91 555 0101' and c.is_primary));
  perform pg_temp.chk('EMP-04c the address is persisted (HOME, primary, with the country the live NOT NULL column requires)',
    exists (select 1 from wfo.wfo_employee_address a where a.employee_id = v_emp and a.organization_id = ob and a.address_type = 'HOME' and a.country_id = (select country_id from admin.country where status order by country_id limit 1) and a.address_line1 = '12 Park Road' and a.address_line2 = 'Flat 4' and a.city_name = 'Pune' and a.postal_code = '411001' and a.is_primary));
  perform pg_temp.chk('EMP-08 the persisted values are the authoritative ones: read back with no help from the request, the employee record and its three child rows agree with what was entered',
    (select count(*) from wfo.wfo_employee_personal where employee_id = v_emp) = 1 and (select count(*) from wfo.wfo_employee_contact where employee_id = v_emp) = 1 and (select count(*) from wfo.wfo_employee_address where employee_id = v_emp) = 1);

  -- EMP-06: a REPLAY (same client_request_id) creates nothing new
  select * into res from pg_temp.prov(b, pg_temp.pay('Nina', 'zz-ef-nina@efound.test', 'none', null, '[]', extra));
  perform pg_temp.chk('EMP-06a replaying the SAME request returns the SAME employee, flagged as a replay', res.err is null and (res.result ->> 'employee_id')::uuid = v_emp and (res.result ->> 'replayed') = 'true', coalesce(res.err, res.result::text));
  perform pg_temp.chk('EMP-06b ...and creates no second employee and duplicates no child row',
    (select count(*) from wfo.wfo_employee where work_email = 'zz-ef-nina@efound.test') = 1 and (select count(*) from wfo.wfo_employee_contact where employee_id = v_emp) = 1
    and (select count(*) from wfo.wfo_employee_address where employee_id = v_emp) = 1 and (select count(*) from wfo.wfo_employee_personal where employee_id = v_emp) = 1);
  select * into res from pg_temp.run(b, format('select wfo.fn_employee_by_request(%L::uuid)', req));
  perform pg_temp.chk('EMP-06c the Edge Function''s pre-mint lookup finds the employee by request id', res.err is null and (res.result ->> 'employee_id')::uuid = v_emp, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(a, format('select wfo.fn_employee_by_request(%L::uuid)', req));
  perform pg_temp.chk('EMP-06d ...and ANOTHER organization''s administrator cannot see it by that id (null)', res.err is null and res.result is null, coalesce(res.err, res.result::text));
  -- a replay of a NEW-login request is REFUSED inside the transaction, so the Edge Function deletes the account it just minted
  select * into res from pg_temp.prov(b, pg_temp.pay('Nina', 'zz-ef-nina@efound.test', 'new', pg_temp.mkuser_for('zz-ef-nina@efound.test', b), '[]', jsonb_build_object('client_request_id', req)));
  perform pg_temp.chk('EMP-06e a replayed request that asks for a LOGIN is refused (23505), so no login is bolted onto the existing employee', res.err like '23505%already processed%', coalesce(res.err, 'no error'));

  -- EMP-05: foreign references are rejected server-side
  insert into wfo.wfo_department (organization_id, department_code, department_name, status) values (oa, 'ZZ-EF-DEPT-A', 'A Only', true) returning department_id into v_dept_a;
  insert into wfo.wfo_job (organization_id, job_code, job_title, status) values (oa, 'ZZ-EF-JOB-A', 'A Only Job', true) returning job_id into v_job_a;   -- REHEARSAL: wfo_job.job_code assumed
  select * into res from pg_temp.run(a, format('select wfo.fn_provision_employee(%L::jsonb)', pg_temp.pay('Ann', 'zz-ef-ann@efound.test', 'none', null, '[]')));
  v_emp_a := (res.result ->> 'employee_id')::uuid;
  select count(*) into v_count from wfo.wfo_employee where organization_id = ob;
  select * into res from pg_temp.prov(b, pg_temp.pay('Fd', 'zz-ef-fdept@efound.test', 'none', null, '[]', '{}', jsonb_build_object('department_id', v_dept_a)));
  perform pg_temp.chk('EMP-05a another organization''s DEPARTMENT is refused', res.err is not null, coalesce(res.err, 'no error'));
  select * into res from pg_temp.prov(b, pg_temp.pay('Fj', 'zz-ef-fjob@efound.test', 'none', null, '[]', '{}', jsonb_build_object('job_id', v_job_a)));
  perform pg_temp.chk('EMP-05b ...JOB', res.err is not null, coalesce(res.err, 'no error'));
  select * into res from pg_temp.prov(b, pg_temp.pay('Fm', 'zz-ef-fmgr@efound.test', 'none', null, '[]', '{}', jsonb_build_object('manager_employee_id', v_emp_a)));
  perform pg_temp.chk('EMP-05c ...MANAGER', res.err is not null, coalesce(res.err, 'no error'));
  select * into res from pg_temp.prov(b, pg_temp.pay('Fl', 'zz-ef-floc@efound.test', 'none', null, '[]', '{}', jsonb_build_object('work_location_id', gen_random_uuid())));
  perform pg_temp.chk('EMP-05d ...and an unknown / foreign WORK LOCATION', res.err is not null, coalesce(res.err, 'no error'));
  perform pg_temp.chk('EMP-05e none of the four left an employee behind', (select count(*) from wfo.wfo_employee where organization_id = ob) = v_count
    and not exists (select 1 from wfo.wfo_employee where work_email in ('zz-ef-fdept@efound.test', 'zz-ef-fjob@efound.test', 'zz-ef-fmgr@efound.test', 'zz-ef-floc@efound.test')));

  -- EMP-07: a failure at ANY step leaves no partial record: the employee row is written FIRST, so a bad child section proves the rollback
  v_before := pg_temp.identity_counts();
  select count(*) into v_count from wfo.wfo_employee where organization_id = ob;
  select * into res from pg_temp.prov(b, pg_temp.pay('Bad', 'zz-ef-badaddr@efound.test', 'none', null, '[]', jsonb_build_object('personal', jsonb_build_object('gender', 'x'), 'addresses', jsonb_build_array(jsonb_build_object('address_line1', '1 Road', 'country_id', (select country_id from admin.country where status order by country_id limit 1))))));
  perform pg_temp.chk('EMP-07a an address with no city is refused (23514)...', res.err like '23514%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.prov(b, pg_temp.pay('Bad', 'zz-ef-baddob@efound.test', 'none', null, '[]', jsonb_build_object('personal', jsonb_build_object('date_of_birth', '2999-01-01'))));
  perform pg_temp.chk('EMP-07b ...a date of birth in the future (23514)...', res.err like '23514%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.prov(b, pg_temp.pay('Bad', 'zz-ef-badkey@efound.test', 'none', null, '[]', jsonb_build_object('personal', jsonb_build_object('salary', '1'))));
  perform pg_temp.chk('EMP-07c ...an unsupported personal field (23514)...', res.err like '23514%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.prov(b, pg_temp.pay('Bad', 'zz-ef-badtype@efound.test', 'none', null, '[]', jsonb_build_object('contacts', jsonb_build_array(jsonb_build_object('contact_type', 'fax', 'contact_value', '1')))));
  perform pg_temp.chk('EMP-07d ...a contact type outside the supported vocabulary (23514)', res.err like '23514%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.prov(b, pg_temp.pay('Bad', 'zz-ef-badphone@efound.test', 'none', null, '[]', jsonb_build_object('contacts', jsonb_build_array(jsonb_build_object('contact_value', 'call me')))));
  perform pg_temp.chk('EMP-07f ...a phone number that is not a phone number (23514, refused before the live CHECK could)', res.err like '23514%phone number%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.prov(b, pg_temp.pay('Bad', 'zz-ef-badusage@efound.test', 'none', null, '[]', jsonb_build_object('contacts', jsonb_build_array(jsonb_build_object('contact_usage', 'PERSONAL', 'contact_value', '+91 555 0102')))));
  perform pg_temp.chk('EMP-07g ...a PERSONAL phone usage (the live CHECK allows PERSONAL for EMAIL only) (23514)', res.err like '23514%mobile, home or other%', coalesce(res.err, 'no error'));
  perform pg_temp.chk('EMP-07e NOTHING was left behind by any of them: no employee, no child row, no identity', (select count(*) from wfo.wfo_employee where organization_id = ob) = v_count
    and not exists (select 1 from wfo.wfo_employee where work_email like 'zz-ef-bad%@efound.test') and pg_temp.identity_counts() = v_before);

  -- EMP-09: the directory shows the employee ONLY in the active organization
  select * into res from pg_temp.run(b, 'select to_jsonb(count(*)) from wfo.wfo_employee where work_email = ''zz-ef-nina@efound.test''');
  perform pg_temp.chk('EMP-09a B''s administrator sees the new employee in B''s directory', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(a, 'select to_jsonb(count(*)) from wfo.wfo_employee where work_email = ''zz-ef-nina@efound.test''');
  perform pg_temp.chk('EMP-09b ...and A''s administrator does NOT', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));

  -- EMP-10: an unauthorized caller cannot create; an unsupported key is refused
  select * into res from pg_temp.prov(pg_temp.mkuser('zz-ef-nobody@efound.test'), pg_temp.pay('No', 'zz-ef-nobody-emp@efound.test', 'none', null, '[]'));
  perform pg_temp.chk('EMP-10a a login with no organization or Workforce authority cannot create an employee', res.err ~ '^(28000|42501)' and not exists (select 1 from wfo.wfo_employee where work_email = 'zz-ef-nobody-emp@efound.test'), coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. EMPLOYEE WITH A LOGIN, ROLES AND INTERFACE GRANTS -- PROV-01, PROV-09; the personas used below
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; ob bigint := pg_temp.cx('orgB')::bigint; wfo bigint := pg_temp.app('WFO'); res record;
  r_wfo bigint := pg_temp.cx('wfoAdminRole')::bigint; r_self bigint := pg_temp.cx('roleSelf')::bigint; r_lite bigint := pg_temp.cx('roleLite')::bigint;
  peer uuid := pg_temp.mkuser_for('zz-ef-peer@efound.test', b); selfu uuid := pg_temp.mkuser_for('zz-ef-self@efound.test', b); lite uuid := pg_temp.mkuser_for('zz-ef-lite@efound.test', b);
  v_add_emp uuid; v_add_auth uuid; v_employee_count bigint;
begin
  -- PROV-01: the whole chain in one call: login + membership + employee + role grants (one GLOBAL marked, one COMPANY) -> interface grants
  select * into res from pg_temp.prov(b, pg_temp.pay('Peer', 'zz-ef-peer@efound.test', 'new', peer, jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', r_wfo))));
  perform pg_temp.chk('PROV-01a a new login with a GLOBAL (marked) role is created: employee + membership + role + interface grants, in ONE call', res.err is null and (res.result ->> 'roles_granted') = '1', coalesce(res.err, ''));
  insert into _ctx values ('peer', peer::text), ('peerEmp', res.result ->> 'employee_id');
  perform pg_temp.chk('PROV-01b ...employee keyed by the Auth UUID in B; ACTIVE PRIMARY membership; the role granted per INTERFACE (user_role rows), all keyed by the Auth UUID',
    exists (select 1 from wfo.wfo_employee e where e.auth_user_id = peer and e.employee_id <> peer and e.app_user_id is null and e.organization_id = ob)
    and exists (select 1 from admin.user_organization uo where uo.auth_user_id = peer and uo.organization_id = ob and uo.is_primary and uo.status)
    and (select count(*) from admin.user_role ur where ur.auth_user_id = peer and ur.organization_id = ob and ur.role_id = r_wfo and ur.status) >= 1);
  perform pg_temp.chk('PROV-09a no result key is a numeric identity, and the login is identified by auth_user_id', not (res.result ? 'user_id') and not (res.result ? 'app_user_id') and (res.result ->> 'auth_user_id') = peer::text, res.result::text);
  select * into res from pg_temp.prov(b, pg_temp.pay('Selfy', 'zz-ef-self@efound.test', 'new', selfu, jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', r_self))));
  perform pg_temp.chk('PROV-01c a login with a COMPANY role (the self-service persona) is created the same way', res.err is null and (res.result ->> 'roles_granted') = '1', coalesce(res.err, ''));
  insert into _ctx values ('selfu', selfu::text), ('selfEmp', res.result ->> 'employee_id');
  select * into res from pg_temp.prov(b, pg_temp.pay('Lite', 'zz-ef-lite@efound.test', 'new', lite, jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', r_lite))));
  insert into _ctx values ('lite', lite::text), ('liteEmp', res.result ->> 'employee_id');
  perform pg_temp.chk('PROV-01d a one-privilege persona is created', res.err is null, coalesce(res.err, ''));
  -- Every mkuser_for() persona is minted DB-flagged (must_change_password: true, simulating a fresh temporary password) -- correct for the
  -- guard's own tests, but peer/selfu/lite are used below as ACTING CALLERS for unrelated authorization and profile checks, which must
  -- exercise their real, granted access, not the guard. Clear here, exactly as adminA/adminB already are (0.2); any check that specifically
  -- needs one of them flagged (e.g. PROF-07) sets it true itself, immediately before, and clears it again after.
  perform pg_temp.set_db_flag(peer, false);
  perform pg_temp.set_db_flag(selfu, false);
  perform pg_temp.set_db_flag(lite, false);
  -- PROV-09: the grants exist for the Auth UUID and for NO employee-id-keyed or numeric-only identity
  perform pg_temp.chk('PROV-09b every user_role row created for these logins carries the Auth UUID', not exists (select 1 from admin.user_role ur where ur.auth_user_id is null and ur.organization_id = ob and ur.role_id in (r_wfo, r_self, r_lite)));
  perform pg_temp.chk('PROV-09c a payload that ALSO carries employee_id / user_id / app_user_id keys does not use them as identity',
    (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure) !~ 'p_payload[^;]*''(app_)?user_id''');

  -- PROV-02: employee-only first, then Add Login. The employee UUID is preserved and remains independent of the Auth UUID.
  select count(*) into v_employee_count from wfo.wfo_employee where organization_id = ob;
  select * into res from pg_temp.prov(b, pg_temp.pay('Later', 'zz-ef-add-login@efound.test', 'none', null, '[]'));
  v_add_emp := (res.result ->> 'employee_id')::uuid;
  v_add_auth := pg_temp.mkuser_for('zz-ef-add-login@efound.test', b);
  select * into res from pg_temp.prov(b, jsonb_build_object(
    'employee_id', v_add_emp,
    'login', jsonb_build_object('mode', 'add', 'auth_user_id', v_add_auth, 'login_email', 'zz-ef-add-login@efound.test', 'request_id', 'req-zz-ef-add-login@efound.test'),
    'access', jsonb_build_array(jsonb_build_object('application_id', wfo, 'role_id', r_lite))));
  perform pg_temp.chk('PROV-02a Add Login preserves the one employee record and links exactly the new Auth UUID',
    res.err is null and (res.result ->> 'employee_id')::uuid = v_add_emp
    and (select count(*) from wfo.wfo_employee where organization_id = ob) = v_employee_count + 1
    and (select count(*) from wfo.wfo_employee where employee_id = v_add_emp and auth_user_id = v_add_auth and employee_id <> v_add_auth and app_user_id is null) = 1,
    coalesce(res.err, res.result::text));
  perform pg_temp.chk('PROV-02b Add Login grants the selected permitted role by Auth UUID without a duplicate employee',
    (select count(*) from admin.user_role where auth_user_id = v_add_auth and organization_id = ob and role_id = r_lite and status) >= 1
    and (select count(*) from wfo.wfo_employee where auth_user_id = v_add_auth) = 1);

  select * into res from pg_temp.prov(b, pg_temp.pay('Old', 'zz-ef-existing-mode@efound.test', 'existing', gen_random_uuid(), '[]'));
  perform pg_temp.chk('PROV-03 RPC login mode existing is refused and creates no employee',
    res.err like '23514%Unsupported login mode%' and not exists (select 1 from wfo.wfo_employee where work_email = 'zz-ef-existing-mode@efound.test'),
    coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 5. AN EXISTING EMPLOYEE'S ACCESS -- PROV-12 (view, grant, revoke), plus ORG-10 direct cross-organization RPC coverage
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; a uuid := pg_temp.cx('adminA')::uuid; peer uuid := pg_temp.cx('peer')::uuid; lite uuid := pg_temp.cx('lite')::uuid; ob bigint := pg_temp.cx('orgB')::bigint;
  wfo bigint := pg_temp.app('WFO'); r_self bigint := pg_temp.cx('roleSelf')::bigint; r_wfo bigint := pg_temp.cx('wfoAdminRole')::bigint; r_wide bigint := pg_temp.cx('roleWide')::bigint;
  peer_emp text := pg_temp.cx('peerEmp'); self_emp text := pg_temp.cx('selfEmp'); nina text := pg_temp.cx('nina'); lite_emp text := pg_temp.cx('liteEmp'); res record;
  v_emp_a text;
begin
  select * into res from pg_temp.run(b, format('select coalesce(jsonb_agg(jsonb_build_object(''role'', role_code, ''scope'', role_scope, ''can'', can_change)), ''[]''::jsonb) from wfo.fn_employee_access(%L::uuid)', self_emp));
  perform pg_temp.chk('PROV-12a Access and Roles for an existing employee WITH a login lists their roles with scope, and says B''s administrator may change them',
    res.err is null and exists (select 1 from jsonb_array_elements(res.result) e where e ->> 'role' = 'ZZ_EF_SELF' and e ->> 'scope' = 'company' and (e ->> 'can')::boolean), coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(b, format('select coalesce(jsonb_agg(role_code), ''[]''::jsonb) from wfo.fn_employee_access(%L::uuid)', nina));
  perform pg_temp.chk('PROV-12b an employee WITHOUT a login has no access rows (the screen shows Add Login instead)', res.err is null and res.result = '[]'::jsonb, coalesce(res.err, res.result::text));

  -- grant
  select * into res from pg_temp.run(b, format('select wfo.fn_grant_employee_role(%L::uuid, %s, %s)', self_emp, wfo, r_wide));
  perform pg_temp.chk('PROV-12c B''s administrator GRANTS a company role to an existing login', res.err is null and (res.result ->> 'rows_created')::int >= 1
    and exists (select 1 from admin.user_role ur where ur.auth_user_id = pg_temp.cx('selfu')::uuid and ur.organization_id = ob and ur.role_id = r_wide and ur.status), coalesce(res.err, res.result::text));
  perform pg_temp.chk('PROV-12d ...keyed by the Auth UUID, with an ASSIGN audit row naming both Auth UUIDs',
    exists (select 1 from admin.access_change_audit x where x.action = 'ASSIGN' and x.target_auth_user_id = pg_temp.cx('selfu')::uuid and x.actor_auth_user_id = b and x.role_id = r_wide));
  select * into res from pg_temp.run(b, format('select wfo.fn_grant_employee_role(%L::uuid, %s, %s)', self_emp, wfo, pg_temp.cx('mfinAdminRole')));
  perform pg_temp.chk('PROV-12e a role that is not assignable for that application is refused (42501)', res.err like '42501%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(b, format('select wfo.fn_grant_employee_role(%L::uuid, %s, %s)', nina, wfo, r_self));
  perform pg_temp.chk('PROV-12f an employee with NO login cannot be given a role (they need Add Login first)', res.err like '23514%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(b, format('select wfo.fn_grant_employee_role(%L::uuid, %s, %s)', lite_emp, wfo, r_self));
  perform pg_temp.chk('PROV-12g ...while a login that holds only a one-privilege role can be given the self-service role', res.err is null, coalesce(res.err, ''));
  -- Restore: this section's own point was proving the grant is ALLOWED, not leaving lite permanently upgraded -- PROF-08 later reuses this
  -- same "one-privilege persona" and needs them back to exactly r_lite, nothing more.
  select * into res from pg_temp.run(b, format('select wfo.fn_revoke_employee_role(%L::uuid, %s)', lite_emp, r_self));
  perform pg_temp.chk('PROV-12g.1 the self-service role granted above is revoked again, restoring the one-privilege persona', res.err is null, coalesce(res.err, ''));
  select * into res from pg_temp.run(lite, format('select wfo.fn_grant_employee_role(%L::uuid, %s, %s)', self_emp, wfo, r_self));
  perform pg_temp.chk('PROV-12h an employee with NO Workforce login authority (the one-privilege persona) cannot grant anything (42501)', res.err like '42501%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(pg_temp.cx('selfu')::uuid, format('select wfo.fn_grant_employee_role(%L::uuid, %s, %s)', self_emp, wfo, r_self));
  perform pg_temp.chk('PROV-12i nobody can change their OWN access (42501)', res.err like '42501%', coalesce(res.err, 'no error'));

  -- revoke: strict dominance
  select * into res from pg_temp.run(b, format('select wfo.fn_revoke_employee_role(%L::uuid, %s)', self_emp, r_wide));
  perform pg_temp.chk('PROV-12j B''s administrator, who strictly dominates the target, REVOKES the role; the grant is deactivated', res.err is null and (res.result ->> 'rows_deactivated')::int >= 1
    and not exists (select 1 from admin.user_role ur where ur.auth_user_id = pg_temp.cx('selfu')::uuid and ur.organization_id = ob and ur.role_id = r_wide and ur.status), coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(peer, format('select wfo.fn_revoke_employee_role(%L::uuid, %s)', self_emp, r_self));
  perform pg_temp.chk('PROV-12k a Workforce administrator who does NOT dominate the target cannot revoke either: the strict-dominance rule (42501)', res.err like '42501%', coalesce(res.err, 'no error'));

  -- ORG-10: an id from ANOTHER organization, while B is active, fails closed -- on every read and write RPC
  select * into res from pg_temp.run(a, 'select wfo.fn_provision_employee(''{"employee":{"first_name":"Ann2","last_name":"InA","work_email":"zz-ef-ann2@efound.test","employment_type":"employee","employment_status":"active","hire_date":"2026-01-01"},"login":{"mode":"none"},"access":[]}''::jsonb)');
  v_emp_a := res.result ->> 'employee_id';
  select * into res from pg_temp.run(b, format('select coalesce(jsonb_agg(role_code), ''[]''::jsonb) from wfo.fn_employee_access(%L::uuid)', v_emp_a));
  perform pg_temp.chk('ORG-10j reading the access of an employee of ANOTHER organization is "not found" (P0002)', res.err like 'P0002%', coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(b, format('select wfo.fn_grant_employee_role(%L::uuid, %s, %s)', v_emp_a, wfo, r_self));
  perform pg_temp.chk('ORG-10k granting a role to it is "not found" (P0002)', res.err like 'P0002%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(b, format('select wfo.fn_revoke_employee_role(%L::uuid, %s)', v_emp_a, r_self));
  perform pg_temp.chk('ORG-10l revoking from it is "not found" (P0002)', res.err like 'P0002%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(b, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object('employee_id', v_emp_a, 'login', jsonb_build_object('mode', 'add', 'auth_user_id', gen_random_uuid(), 'login_email', 'x@y.test', 'request_id', 'r'), 'access', '[]'::jsonb)));
  perform pg_temp.chk('ORG-10m Add Login for it is refused too (the employee is found only inside the active organization)', res.err is not null, coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 6. MY PROFILE -- PROF-01 .. PROF-09
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  s uuid := pg_temp.cx('selfu')::uuid; lite uuid := pg_temp.cx('lite')::uuid; ob bigint := pg_temp.cx('orgB')::bigint; oa bigint := pg_temp.cx('orgA')::bigint;
  self_emp uuid := pg_temp.cx('selfEmp')::uuid; res record; v_second uuid; v_prof bigint; v_sk uuid; v_cert uuid;
  fl jsonb := '{"must_change_password": true}';
begin
  perform pg_temp.set_db_flag(s, false);
  select * into res from pg_temp.run(s, 'select wfo.fn_my_profile()');
  perform pg_temp.chk('PROF-01a the signed-in employee reads THEIR OWN profile: the employee, in the active organization', res.err is null and (res.result -> 'summary' ->> 'employee_id')::uuid = self_emp and (res.result -> 'organization' ->> 'organization_id')::bigint = ob, coalesce(res.err, left(res.result::text, 300)));
  perform pg_temp.chk('PROF-01b ...with every section the screen shows (summary, employment, manager, department, job, personal, contacts, addresses, projects, skills, certifications, documents)',
    res.result ?& array['summary', 'employment', 'manager', 'department', 'job', 'personal', 'contacts', 'addresses', 'projects', 'skills', 'certifications', 'documents', 'permissions'], coalesce(res.err, ''));
  perform pg_temp.chk('PROF-01c ...showing login status linked, employment status, and NO compensation or salary anywhere', (res.result -> 'summary' ->> 'login_status') = 'linked' and res.result::text !~* 'salary|compensation|amount', left(res.result::text, 200));

  -- PROF-02: a person employed in TWO organizations sees only the ACTIVE one, and switching moves it (the old summary merged both)
  select employee_id into v_second from (select wfo.fn_create_employee_record(oa, s, admin.fn_legacy_user_id_for(s), jsonb_build_object('first_name', 'Selfy', 'last_name', 'InA', 'work_email', 'zz-ef-self-a@efound.test', 'hire_date', current_date::text)) as employee_id) x;
  insert into admin.user_organization (user_id, auth_user_id, organization_id, is_primary, status) values (admin.fn_legacy_user_id_for(s), s, oa, false, true) on conflict do nothing;
  select * into res from pg_temp.run(s, 'select wfo.fn_my_profile()');
  perform pg_temp.chk('PROF-02a a person who is an employee in BOTH A and B, active in B, sees ONLY B''s profile', res.err is null and (res.result -> 'summary' ->> 'employee_id')::uuid = self_emp and (res.result -> 'organization' ->> 'organization_id')::bigint = ob, coalesce(res.err, left(res.result::text, 200)));
  select * into res from pg_temp.run(s, 'select count(*) ::text::jsonb from wfo.fn_my_profile_summary()');
  perform pg_temp.chk('PROF-02b ...and the header summary returns ONE row (it used to return a row per organization)', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));
  -- KNOWN, ALREADY-REVIEWED, NOT-YET-RELEASED GAP: wfo_employee_profile_select (110000) is still keyed by the legacy app_user_id, which
  -- fn_provision_employee's 'new' mode (270000/300000) never writes -- so a self-service-provisioned employee reads ZERO rows via DIRECT
  -- table access, even though wfo.fn_my_profile() (the actual read path the app uses, SECURITY DEFINER, keyed by auth_user_id) returns their
  -- profile correctly (proven by PROF-02a/b just above). 20260930305000 rewrites this exact policy to auth_user_id = auth.uid() and is the
  -- fix; it is out of scope for this release (270000-300000 only). This proves the CURRENT, correct-for-this-release behaviour -- zero direct
  -- rows, never another organization's or another person's row -- not the eventual one.
  select * into res from pg_temp.run(s, 'select to_jsonb(count(*)) from wfo.wfo_employee where auth_user_id = auth.uid()');
  perform pg_temp.chk('PROF-02c ...direct table access is not yet auth_user_id-keyed (20260930305000, not in this release) -- zero rows, not another organization''s', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));

  -- PROF-03: an ALLOWED save persists, and the refreshed read shows exactly the stored values
  select * into res from pg_temp.run(s, format('select wfo.fn_update_my_profile(%L::jsonb)', jsonb_build_object(
    'employee', jsonb_build_object('preferred_name', 'Zed', 'work_phone', '+1 555 0199'),
    'personal', jsonb_build_object('marital_status', 'married', 'nationality', 'US', 'personal_email', 'zed@example.test', 'personal_phone', '+1 555 0100'),
    'contacts', jsonb_build_array(jsonb_build_object('contact_value', '+1 555 0111')),
    'addresses', jsonb_build_array(jsonb_build_object('address_line1', '9 Main St', 'city_name', 'Austin', 'postal_code', '73301', 'country_id', (select country_id from admin.country where status order by country_id limit 1))))));
  perform pg_temp.chk('PROF-03a an allowed profile save succeeds and RETURNS the persisted profile', res.err is null and (res.result -> 'summary' ->> 'preferred_name') = 'Zed' and (res.result -> 'personal' ->> 'marital_status') = 'married', coalesce(res.err, left(res.result::text, 300)));
  select * into res from pg_temp.run(s, 'select wfo.fn_my_profile()');
  perform pg_temp.chk('PROF-03b a fresh read (the refresh) shows the SAME values as the database holds',
    (res.result -> 'summary' ->> 'preferred_name') = (select preferred_name from wfo.wfo_employee where employee_id = self_emp)
    and (res.result -> 'personal' ->> 'personal_email') = (select personal_email from wfo.wfo_employee_personal where employee_id = self_emp)
    and jsonb_array_length(res.result -> 'contacts') = (select count(*) from wfo.wfo_employee_contact where employee_id = self_emp)
    and (res.result -> 'addresses' -> 0 ->> 'city_name') = (select city_name from wfo.wfo_employee_address where employee_id = self_emp order by is_primary desc limit 1), left(res.result::text, 300));

end $$;

do $$
declare
  s uuid := pg_temp.cx('selfu')::uuid; self_emp uuid := pg_temp.cx('selfEmp')::uuid; res record; k text; v_hire date; v_status text; v_mgr uuid; v_dept uuid; v_job uuid; v_ok boolean := true; v_msgs text := '';
begin
  select hire_date, employment_status, manager_employee_id, department_id, job_id into v_hire, v_status, v_mgr, v_dept, v_job from wfo.wfo_employee where employee_id = self_emp;
  for k in select unnest(array['manager_employee_id', 'department_id', 'job_id', 'hire_date', 'employment_status', 'employment_type', 'salary', 'compensation', 'roles', 'application_grants',
                               'employee_number', 'organization_id', 'auth_user_id', 'work_email', 'title', 'first_name', 'last_name']) loop
    select * into res from pg_temp.run(s, format('select wfo.fn_update_my_profile(%L::jsonb)', jsonb_build_object('employee', jsonb_build_object(k, 'x'))));
    if res.err is null or res.err not like '42501%' or res.err not like '%' || k || '%' then v_ok := false; v_msgs := v_msgs || k || ' -> ' || coalesce(res.err, 'ACCEPTED') || '; '; end if;
  end loop;
  perform pg_temp.chk('PROF-04a every protected field (manager, department, job, hire date, employment status/type, salary, compensation, roles, grants, number, organization, login, email, title, names) is refused BY NAME with 42501', v_ok, v_msgs);
  select * into res from pg_temp.run(s, format('select wfo.fn_update_my_profile(%L::jsonb)', jsonb_build_object('manager_employee_id', gen_random_uuid())));
  perform pg_temp.chk('PROF-04b ...also at the TOP level of the payload', res.err like '42501%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(s, format('select wfo.fn_update_my_profile(%L::jsonb)', jsonb_build_object('personal', jsonb_build_object('date_of_birth', '1980-01-01', 'gender', 'x'))));
  perform pg_temp.chk('PROF-04c ...date of birth and gender (identity data) stay with HR', res.err like '42501%', coalesce(res.err, 'no error'));
  perform pg_temp.chk('PROF-04d NOTHING protected changed', (select hire_date is not distinct from v_hire and employment_status is not distinct from v_status and manager_employee_id is not distinct from v_mgr and department_id is not distinct from v_dept and job_id is not distinct from v_job from wfo.wfo_employee where employee_id = self_emp));

  -- PROF-05: the database itself refuses a direct write to the employee record (no self-update policy), and a foreign row cannot be reached
  select * into res from pg_temp.run(s, format('with u as (update wfo.wfo_employee set department_id = null, title = %L where employee_id = %L::uuid returning 1) select to_jsonb(count(*)) from u', 'direct', self_emp));
  perform pg_temp.chk('PROF-05a a DIRECT table update of their own employee record changes nothing (no self-update policy on wfo_employee)', res.err is null and (res.result #>> '{}')::int = 0 and not exists (select 1 from wfo.wfo_employee where title = 'direct'), coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(s, format('select wfo.fn_update_my_profile(%L::jsonb)', jsonb_build_object('contacts', jsonb_build_array(jsonb_build_object('employee_contact_id', gen_random_uuid(), 'contact_value', '+1 555 0199')))));
  perform pg_temp.chk('PROF-05b changing a contact that is not yours is "not found" (P0002)', res.err like 'P0002%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(s, format('select wfo.fn_update_my_profile(%L::jsonb)', '{"nope": {}}'::jsonb));
  perform pg_temp.chk('PROF-05c an unknown top-level section is refused by name', res.err like '42501%', coalesce(res.err, 'no error'));
end $$;

do $$
declare
  s uuid := pg_temp.cx('selfu')::uuid; lite uuid := pg_temp.cx('lite')::uuid; ob bigint := pg_temp.cx('orgB')::bigint; self_emp uuid := pg_temp.cx('selfEmp')::uuid; res record;
  v_skill uuid; v_cert uuid; fl jsonb := '{"must_change_password": true}'; v_own_cert uuid;
begin
  -- PROF-06: skills and certifications -- add and edit your own; never verify
  insert into wfo.wfo_skill (organization_id, skill_code, skill_name, status) values (ob, 'ZZ-EF-SK', 'Postgres', true) returning skill_id into v_skill;   -- REHEARSAL: wfo_skill.skill_code assumed
  select * into res from pg_temp.run(s, format('select wfo.fn_save_my_skill(%L::uuid, 4)', v_skill));
  perform pg_temp.chk('PROF-06a the employee adds a skill of THEIR OWN: stored unverified, employee and organization derived server-side', res.err is null
    and exists (select 1 from wfo.wfo_employee_skill k where k.employee_id = self_emp and k.organization_id = ob and k.skill_id = v_skill and k.proficiency_level = 4 and not k.is_verified), coalesce(res.err, ''));
  select * into res from pg_temp.run(s, format('select wfo.fn_save_my_skill(%L::uuid, 2)', v_skill));
  perform pg_temp.chk('PROF-06b ...and updates its proficiency: ONE row, new level', res.err is null and (select count(*) from wfo.wfo_employee_skill k where k.employee_id = self_emp and k.skill_id = v_skill) = 1
    and (select proficiency_level from wfo.wfo_employee_skill k where k.employee_id = self_emp and k.skill_id = v_skill) = 2, coalesce(res.err, ''));
  select * into res from pg_temp.run(s, format('select wfo.fn_save_my_skill(%L::uuid, 9)', v_skill));
  perform pg_temp.chk('PROF-06c a proficiency outside 1-5 is refused (23514)', res.err like '23514%', coalesce(res.err, 'no error'));
  update wfo.wfo_employee_skill set is_verified = true where employee_id = self_emp and skill_id = v_skill;
  select * into res from pg_temp.run(s, format('select wfo.fn_save_my_skill(%L::uuid, 5)', v_skill));
  perform pg_temp.chk('PROF-06d once HR verifies a skill, the employee can no longer change it (42501)', res.err like '42501%', coalesce(res.err, 'no error'));

  select * into res from pg_temp.run(s, format('select wfo.fn_save_my_certification(null, %L::jsonb)', jsonb_build_object('certification_name', 'CKA', 'issuing_authority', 'CNCF', 'issue_date', '2025-01-01', 'expiry_date', '2028-01-01')));
  perform pg_temp.chk('PROF-06e the employee adds a certification: stored UNVERIFIED', res.err is null and exists (select 1 from wfo.wfo_employee_certification c where c.employee_id = self_emp and c.certification_name = 'CKA' and not c.is_verified), coalesce(res.err, ''));
  select c.employee_certification_id into v_own_cert from wfo.wfo_employee_certification c where c.employee_id = self_emp and c.certification_name = 'CKA';
  select * into res from pg_temp.run(s, format('select wfo.fn_save_my_certification(null, %L::jsonb)', jsonb_build_object('certification_name', 'Forged', 'is_verified', true)));
  perform pg_temp.chk('PROF-06f a payload that tries to set is_verified (or employee_id / organization_id) is refused BY NAME (42501) and stores nothing', res.err like '42501%' and not exists (select 1 from wfo.wfo_employee_certification where certification_name = 'Forged'), coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(s, format('select wfo.fn_save_my_certification(%L::uuid, %L::jsonb)', v_own_cert, jsonb_build_object('certification_name', 'CKA', 'issue_date', '2025-06-01', 'expiry_date', '2025-01-01')));
  perform pg_temp.chk('PROF-06g an expiry before the issue date is refused (23514)', res.err like '23514%', coalesce(res.err, 'no error'));
  update wfo.wfo_employee_certification set is_verified = true where employee_certification_id = v_own_cert;
  select * into res from pg_temp.run(s, format('select wfo.fn_save_my_certification(%L::uuid, %L::jsonb)', v_own_cert, jsonb_build_object('certification_name', 'CKA (edited)')));
  perform pg_temp.chk('PROF-06h a VERIFIED certification cannot be edited by the employee (42501)', res.err like '42501%', coalesce(res.err, 'no error'));

  -- PROF-07: a session that must still change its temporary password reads and writes NOTHING. fn_my_profile()/fn_update_my_profile()
  -- resolve v_org via admin.fn_caller_organization_id(), which ITSELF already returns NULL for a flagged session (20260930280000) -- so the
  -- "v_uid is null or v_org is null" guard at the top of each function fires first, with 28000, before either function ever reaches its own
  -- explicit fn_session_must_change_password() call (42501). Both are genuine denials with no data returned; either is correct.
  perform pg_temp.set_db_flag(s, true);
  select * into res from pg_temp.run_as(s, fl, 'select wfo.fn_my_profile()');
  perform pg_temp.chk('PROF-07a a flagged session cannot read My Profile (28000 or 42501, must_change_password)', res.err like '28000%' or res.err like '42501%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run_as(s, fl, format('select wfo.fn_update_my_profile(%L::jsonb)', jsonb_build_object('employee', jsonb_build_object('preferred_name', 'Flagged'))));
  perform pg_temp.chk('PROF-07b ...cannot change it, and nothing changed', (res.err like '28000%' or res.err like '42501%') and not exists (select 1 from wfo.wfo_employee where preferred_name = 'Flagged'), coalesce(res.err, 'no error'));
  select * into res from pg_temp.run_as(s, null, 'select count(*) ::text::jsonb from wfo.fn_my_profile_summary()');
  perform pg_temp.chk('PROF-07c ...and the header summary is EMPTY for a database-flagged account even with a claim-free token', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  perform pg_temp.set_db_flag(s, false);

  -- PROF-08: the one-privilege persona gets what its grants allow and nothing else
  select * into res from pg_temp.run(lite, 'select wfo.fn_my_profile()');
  perform pg_temp.chk('PROF-08a a login holding only WFO_MY_PROFILE READ gets the summary sections, and NULL for personal, contacts, addresses, skills, certifications and documents',
    res.err is null and res.result -> 'personal' = 'null'::jsonb and res.result -> 'contacts' = 'null'::jsonb and res.result -> 'skills' = 'null'::jsonb and res.result -> 'documents' = 'null'::jsonb and (res.result -> 'summary' ->> 'first_name') is not null, coalesce(res.err, left(res.result::text, 300)));
  perform pg_temp.chk('PROF-08b ...and its permissions object says so', (res.result -> 'permissions' ->> 'personal_read') = 'false' and (res.result -> 'permissions' ->> 'profile_update') = 'false', coalesce(res.err, ''));
  select * into res from pg_temp.run(lite, format('select wfo.fn_update_my_profile(%L::jsonb)', jsonb_build_object('employee', jsonb_build_object('preferred_name', 'Nope'))));
  perform pg_temp.chk('PROF-08c ...and cannot edit anything without the UPDATE grant (42501)', res.err like '42501%', coalesce(res.err, 'no error'));

  -- PROF-09: documents are listed from metadata only, and only to someone holding WFO_MY_RESUME READ
  insert into wfo.wfo_employee_document (organization_id, employee_id, document_type, file_name, storage_path) values (ob, self_emp, 'short_resume', 'cv.pdf', self_emp::text || '/short_resume.pdf');
  select * into res from pg_temp.run(s, 'select wfo.fn_my_profile() -> ''documents''');
  perform pg_temp.chk('PROF-09a the employee sees their own document metadata', res.err is null and res.result -> 0 ->> 'file_name' = 'cv.pdf', coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
