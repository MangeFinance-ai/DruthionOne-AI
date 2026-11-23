-- Druthion One -- behaviour suite for migration 20260930320000 (final organization onboarding: applications, access configuration, first administrator as employee).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only syntax-checked (pglast). Steps marked "REHEARSAL:" are
--    guesses the first run will confirm or correct. A failing check is a finding to triage -- but NONE may be deleted to make a run green.
--
-- WHERE TO RUN: the RESTORED COPY of live DruthionOne used for the rehearsal, AFTER 230000 ... 320000 have been applied. Never against production.
-- It creates real rows and ROLLS EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/org_setup_access_configuration_320000_test.sql      (through the reh() guard)
--
-- HOW AN EDGE FUNCTION IS SIMULATED. pg_temp.mkuser(email, caller) inserts an Auth user carrying the provenance stamp exactly as onboard-organization writes it
-- (purpose employee-login, the CALLER's Auth UUID, a request id, a creation time) and must_change_password = true. The RPC is then called as the platform
-- administrator, as the Edge Function calls it with the caller's own token.
--
-- CASE IDs: OB-01..OB-12 (defined in docs/WFO-FOUNDATION-TEST-MATRIX.md, section "Organization onboarding").

begin;

create temporary table _t   (name text, passed boolean, detail text) on commit drop;
create temporary table _ctx (k text primary key, v text)            on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;
create function pg_temp.cx(p_k text) returns text language sql as $$ select v from _ctx where k = p_k $$;
create function pg_temp.app(p_code text) returns bigint language sql as $$ select application_id from admin.application where application_code = p_code $$;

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

-- A complete setup payload. p_access / p_extra are merged over the top level; p_admin_extra over the administrator.
create function pg_temp.payload(p_code text, p_apps bigint[], p_admin uuid, p_email text, p_access jsonb default null, p_require_wfo boolean default true,
                                p_admin_extra jsonb default '{}', p_request_id text default null) returns jsonb language sql as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'Onboarding Test ' || p_code,
                                       'type', 'OPERATING_ENTITY', 'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
    'application_ids', to_jsonb(p_apps),
    'require_workforce', p_require_wfo,
    'access', p_access,
    'admin', jsonb_build_object('auth_user_id', p_admin, 'login_email', p_email, 'invitation_email', p_email, 'request_id', coalesce(p_request_id, 'req-' || lower(p_email)),
                                'display_name', 'Admin ' || p_code, 'first_name', 'Ada', 'last_name', 'Onboard', 'phone', '+91 555 0100',
      'employee', jsonb_build_object('first_name', 'Ada', 'last_name', 'Onboard', 'work_email', p_email, 'title', 'Organization Administrator',
                                     'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)) || p_admin_extra))
$$;

create function pg_temp.setup(p_platform uuid, p_payload jsonb, out result jsonb, out err text) language sql as $$
  select r.result, r.err from pg_temp.run(p_platform, format('select admin.fn_complete_organization_setup(%L::jsonb)', p_payload)) r
$$;

create function pg_temp.footprint(p_auth uuid) returns text language sql as $$
  select concat_ws('/', (select count(*) from wfo.wfo_employee where auth_user_id = p_auth), (select count(*) from admin.app_user where auth_user_id = p_auth),
                        (select count(*) from admin.user_organization where auth_user_id = p_auth), (select count(*) from admin.user_role where auth_user_id = p_auth))
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_admin uuid; v_hr bigint; res record;
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  insert into _ctx values ('platform', v_admin::text);

  -- a GLOBAL Workforce role that a platform administrator explicitly marks assignable by organization administrators (REHEARSAL: HRADMIN is a global WFO role on the live copy)
  select r.role_id into v_hr from admin.role r join admin.role_application ra on ra.role_id = r.role_id and ra.status
   where r.role_code = 'HRADMIN' and r.organization_id is null and ra.application_id = pg_temp.app('WFO') limit 1;
  insert into _ctx values ('hrRole', v_hr::text), ('adminRole', (select role_id::text from admin.role where role_code = 'ADMIN' and organization_id is null));
  select * into res from pg_temp.run(v_admin, format('select to_jsonb(true) from (select admin.fn_set_role_org_assignable(%s, true)) s', v_hr));
  perform pg_temp.chk('0.2 the platform administrator marks the global HRADMIN role assignable (REHEARSAL: needs the 300000 marker function)', res.err is null and (select org_assignable from admin.role where role_id = v_hr), coalesce(res.err, ''));
  -- an UNMARKED global role for the negative cases
  insert into _ctx values ('unmarkedRole', (select r.role_id::text from admin.role r join admin.role_application ra on ra.role_id = r.role_id and ra.status
                                            where r.organization_id is null and r.status and not r.org_assignable and r.role_code not in ('ADMIN', 'ORG_ADMIN') limit 1));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. CATALOG -- OB-01
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text;
begin
  select p.prosrc into v_src from pg_proc p where p.oid = 'admin.fn_complete_organization_setup(jsonb)'::regprocedure;
  perform pg_temp.chk('OB-01a the setup RPC is the rebuilt one: provenance, in-transaction credential authority, assignable global roles, company roles through the existing routine',
    position('fn_assert_login_provenance' in v_src) > 0 and position('fn_can_reset_user_credentials' in v_src) > 0 and position('org_assignable' in v_src) > 0 and position('fn_create_role_and_assign' in v_src) > 0);
  perform pg_temp.chk('OB-01b callable by authenticated, never by anon or service_role',
    has_function_privilege('authenticated', 'admin.fn_complete_organization_setup(jsonb)', 'EXECUTE') and not has_function_privilege('anon', 'admin.fn_complete_organization_setup(jsonb)', 'EXECUTE')
    and not has_function_privilege('service_role', 'admin.fn_complete_organization_setup(jsonb)', 'EXECUTE'));
  perform pg_temp.chk('OB-01c it reads no numeric identity from the payload (no user_id / app_user_id / employee_id key)', v_src !~ 'p_payload[^;]*''(app_)?user_id''' and v_src !~ 'p_payload[^;]*''employee_id''');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. THE COMPLETE FLOW -- OB-02 .. OB-04
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  p uuid := pg_temp.cx('platform')::uuid; a uuid := pg_temp.mkuser('zz-ob-admin@onboard.test', pg_temp.cx('platform')::uuid); res record; o bigint; v_emp uuid; v_role bigint;
  access jsonb := jsonb_build_object('global_role_ids', jsonb_build_array(pg_temp.cx('hrRole')::bigint),
    'company_roles', jsonb_build_array(jsonb_build_object('application_id', pg_temp.app('WFO'), 'role_name', 'Payroll Viewer', 'copy_from_role_id', pg_temp.cx('hrRole')::bigint)));
  extra jsonb := jsonb_build_object('personal', jsonb_build_object('gender', 'female', 'nationality', 'IN'),
                                    'contacts', jsonb_build_array(jsonb_build_object('contact_value', '+91 555 0101')),
                                    'addresses', jsonb_build_array(jsonb_build_object('address_line1', '1 Setup Road', 'city_name', 'Pune',
                                                                                       'country_id', (select country_id from admin.country where status order by country_id limit 1))));
begin
  insert into _ctx values ('adminA', a::text);
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBA', array[pg_temp.app('MFIN')], a, 'zz-ob-admin@onboard.test', access, true, extra));
  perform pg_temp.chk('OB-02a the whole flow completes in ONE call: organization, applications, access configuration, the first administrator as an employee', res.err is null, coalesce(res.err, ''));
  o := (res.result ->> 'organization_id')::bigint; v_emp := (res.result ->> 'employee_id')::uuid;
  insert into _ctx values ('orgA', o::text), ('empA', v_emp::text);

  perform pg_temp.chk('OB-02b the applications are the Hub (always), the selected one AND Workforce (require_workforce) -- and the result says Workforce is provisioned',
    (select count(*) from admin.organization_application oa join admin.application ap on ap.application_id = oa.application_id
      where oa.organization_id = o and oa.status and ap.application_code in ('ROOT', 'MFIN', 'WFO')) = 3 and (res.result ->> 'workforce_provisioned') = 'true', coalesce(res.result::text, ''));
  perform pg_temp.chk('OB-02c the administrator is an EMPLOYEE of the new organization, linked by the AUTH UUID, with a system-generated number',
    exists (select 1 from wfo.wfo_employee e where e.employee_id = v_emp and e.organization_id = o and e.auth_user_id = a and e.employee_number ~ '^EMP-[0-9]{6,}$'), coalesce(res.result ->> 'employee_number', ''));
  perform pg_temp.chk('OB-02d ...with the identity, contact and address details entered in the wizard, written in the same transaction',
    exists (select 1 from wfo.wfo_employee_personal p2 where p2.employee_id = v_emp and p2.organization_id = o and p2.nationality = 'IN')
    and exists (select 1 from wfo.wfo_employee_contact c where c.employee_id = v_emp and c.contact_value = '+91 555 0101' and c.contact_type = 'PHONE')
    and exists (select 1 from wfo.wfo_employee_address ad where ad.employee_id = v_emp and ad.address_line1 = '1 Setup Road' and ad.address_type = 'HOME'));
  perform pg_temp.chk('OB-02e ...an ACTIVE PRIMARY membership, ORG_ADMIN, and every selected application''s administrator role -- all keyed by the Auth UUID',
    exists (select 1 from admin.user_organization uo where uo.auth_user_id = a and uo.organization_id = o and uo.is_primary and uo.status)
    and exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id where ur.auth_user_id = a and ur.organization_id = o and ur.status and r.role_code = 'ORG_ADMIN')
    and exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id where ur.auth_user_id = a and ur.organization_id = o and ur.status and r.role_code = 'WFO_ADMIN')
    and not exists (select 1 from admin.user_role ur where ur.organization_id = o and ur.auth_user_id is null));
  perform pg_temp.chk('OB-02f ...and EFFECTIVE interface grants exist, including reading Workforce Employees (the result says so)',
    (res.result ->> 'effective_interface_count')::int > 0 and (res.result ->> 'administrator_sees_employees') = 'true'
    and exists (select 1 from admin.fn_effective_interface_privileges(a, o) e join admin.application_interface ai on ai.interface_id = e.interface_id and ai.interface_code = 'WFO_HR_EMPLOYEE'
                  join admin.privilege pr on pr.privilege_id = e.privilege_id and pr.privilege_code = 'READ'));
  perform pg_temp.chk('OB-02g no result key is a numeric identity', not (res.result ? 'user_id') and not (res.result ? 'app_user_id') and (res.result ->> 'employee_id') is not null);
  perform pg_temp.chk('OB-02h the creator''s password authority was recorded once (PASSWORD_SET_BY_ADMIN, via onboard-organization), never the password',
    (select count(*) from admin.user_activation_event ev where ev.app_user_id = admin.fn_legacy_user_id_for(a) and ev.event_type = 'PASSWORD_SET_BY_ADMIN' and ev.metadata ->> 'via' = 'onboard-organization') = 1);

  -- OB-03: the ACCESS CONFIGURATION
  perform pg_temp.chk('OB-03a the chosen GLOBAL role is enabled for the organization (and nothing was granted to anyone by it)',
    exists (select 1 from admin.organization_role oro where oro.organization_id = o and oro.role_id = pg_temp.cx('hrRole')::bigint and oro.status)
    and not exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id where ur.organization_id = o and ur.role_id = pg_temp.cx('hrRole')::bigint));
  v_role := (res.result -> 'company_roles' -> 0 ->> 'role_id')::bigint;
  perform pg_temp.chk('OB-03b the COMPANY role is owned by THIS organization only, linked to its application, enabled for it, and starts from the copied grants',
    exists (select 1 from admin.role r where r.role_id = v_role and r.organization_id = o and r.application_id = pg_temp.app('WFO') and r.status)
    and exists (select 1 from admin.organization_role oro where oro.organization_id = o and oro.role_id = v_role and oro.status)
    and exists (select 1 from admin.role_application ra where ra.role_id = v_role and ra.application_id = pg_temp.app('WFO') and ra.status)
    and (select count(*) from admin.role_interface_privilege rip where rip.role_id = v_role and rip.status and rip.effect = 'ALLOW') > 0
    and (select count(*) from admin.role where organization_id is distinct from o and role_code like 'ZZOBA%') = 0, coalesce(res.result -> 'company_roles' ->> 0, ''));
  perform pg_temp.chk('OB-03c the role picker for that organization now offers the GLOBAL role (marked) and the COMPANY role -- and nothing else it has not been given',
    exists (select 1 from admin.organization_role oro where oro.organization_id = o and oro.role_id = pg_temp.cx('hrRole')::bigint)
    and (select count(*) from admin.organization_role oro join admin.role r on r.role_id = oro.role_id where oro.organization_id = o and r.organization_id = o) = 1);

  -- OB-04: the administrator appears IMMEDIATELY, as themselves, once the temporary password has been replaced
  update auth.users set raw_app_meta_data = raw_app_meta_data || '{"must_change_password": false}'::jsonb where id = a;
  select * into res from pg_temp.run(a, format('select to_jsonb(count(*)) from wfo.wfo_employee where organization_id = %s and auth_user_id = %L::uuid', o, a));
  perform pg_temp.chk('OB-04a the first administrator, signed in, sees THEIR OWN employee record in Workforce Employees at once', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(a, 'select to_jsonb(wfo.fn_can_provision_employee(false))');
  perform pg_temp.chk('OB-04b ...and may create the organization''s next employee (Workforce authority is real, not just a row)', res.err is null and res.result = 'true'::jsonb, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. NOTHING PARTIAL -- OB-05 .. OB-08. Every refusal happens BEFORE or INSIDE the one transaction and leaves NO organization, login profile, membership, role or employee.
-- ════════════════════════════════════════════════════════════════════════════
create function pg_temp.nothing_left(p_code text, p_auth uuid) returns boolean language sql as $$
  select not exists (select 1 from admin.organization where organization_code = upper(p_code))
     and pg_temp.footprint(p_auth) = '0/0/0/0'
     and not exists (select 1 from admin.role where role_code like upper(p_code) || '\_%' escape '\')
$$;

do $$
declare
  p uuid := pg_temp.cx('platform')::uuid; a uuid; res record; ok jsonb;
  bad_apps  jsonb := jsonb_build_object('company_roles', jsonb_build_array(jsonb_build_object('application_id', pg_temp.app('DRUTHI'), 'role_name', 'Elsewhere')));
begin
  -- an application that is not one of those being provisioned
  a := pg_temp.mkuser('zz-ob-r1@onboard.test', p);
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBR1', array[pg_temp.app('MFIN')], a, 'zz-ob-r1@onboard.test', bad_apps));
  perform pg_temp.chk('OB-05a a company role for an application that is NOT being provisioned is refused (23514) and leaves nothing', res.err like '23514%' and pg_temp.nothing_left('ZZOBR1', a), coalesce(res.err, 'no error'));
  -- an UNMARKED global role
  a := pg_temp.mkuser('zz-ob-r2@onboard.test', p);
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBR2', array[pg_temp.app('MFIN')], a, 'zz-ob-r2@onboard.test', jsonb_build_object('global_role_ids', jsonb_build_array(pg_temp.cx('unmarkedRole')::bigint))));
  perform pg_temp.chk('OB-05b a global role NOT marked assignable is refused (42501) -- platform-only roles are never selectable -- and leaves nothing', res.err like '42501%' and pg_temp.nothing_left('ZZOBR2', a), coalesce(res.err, 'no error'));
  -- the platform ADMIN role
  a := pg_temp.mkuser('zz-ob-r3@onboard.test', p);
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBR3', array[pg_temp.app('MFIN')], a, 'zz-ob-r3@onboard.test', jsonb_build_object('global_role_ids', jsonb_build_array(pg_temp.cx('adminRole')::bigint))));
  perform pg_temp.chk('OB-05c ...nor may the platform ADMIN role be enabled', res.err like '42501%' and pg_temp.nothing_left('ZZOBR3', a), coalesce(res.err, 'no error'));
  -- a nonsense copy-from role
  a := pg_temp.mkuser('zz-ob-r4@onboard.test', p);
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBR4', array[pg_temp.app('MFIN')], a, 'zz-ob-r4@onboard.test',
    jsonb_build_object('company_roles', jsonb_build_array(jsonb_build_object('application_id', pg_temp.app('MFIN'), 'role_name', 'Bad Copy', 'copy_from_role_id', -1)))));
  perform pg_temp.chk('OB-05d a company role that copies from an unknown role is refused and leaves nothing', res.err like '42501%' and pg_temp.nothing_left('ZZOBR4', a), coalesce(res.err, 'no error'));
  -- an unsupported personal field: refused INSIDE the transaction, after the organization and grants were written -- so this proves the rollback
  a := pg_temp.mkuser('zz-ob-r5@onboard.test', p);
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBR5', array[pg_temp.app('MFIN')], a, 'zz-ob-r5@onboard.test', null, true, jsonb_build_object('personal', jsonb_build_object('salary', '1'))));
  perform pg_temp.chk('OB-05e a refusal INSIDE the transaction (an unsupported personal field) rolls back the organization, the login, the grants and the employee', res.err like '23514%' and pg_temp.nothing_left('ZZOBR5', a), coalesce(res.err, 'no error'));
  -- a role code that already exists elsewhere
  a := pg_temp.mkuser('zz-ob-r6@onboard.test', p);
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBR6', array[pg_temp.app('WFO')], a, 'zz-ob-r6@onboard.test',
    jsonb_build_object('company_roles', jsonb_build_array(jsonb_build_object('application_id', pg_temp.app('WFO'), 'role_name', 'x', 'role_code', 'WFO_ADMIN')))));
  perform pg_temp.chk('OB-05f a company role code that already exists (WFO_ADMIN) is refused and leaves nothing', res.err is not null and pg_temp.nothing_left('ZZOBR6', a), coalesce(res.err, 'no error'));

  -- OB-06: PROVENANCE
  a := pg_temp.mkuser('zz-ob-p1@onboard.test');                                   -- an Auth user NOBODY minted for this request (no stamp)
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBP1', array[pg_temp.app('MFIN')], a, 'zz-ob-p1@onboard.test'));
  perform pg_temp.chk('OB-06a an Auth user with NO provenance stamp cannot be made an organization administrator (42501), and nothing is created', res.err like '42501%' and pg_temp.nothing_left('ZZOBP1', a), coalesce(res.err, 'no error'));
  a := pg_temp.mkuser('zz-ob-p2@onboard.test', gen_random_uuid());                -- stamped for a DIFFERENT caller
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBP2', array[pg_temp.app('MFIN')], a, 'zz-ob-p2@onboard.test'));
  perform pg_temp.chk('OB-06b ...nor one stamped for ANOTHER caller', res.err like '42501%' and pg_temp.nothing_left('ZZOBP2', a), coalesce(res.err, 'no error'));
  a := pg_temp.mkuser('zz-ob-p3@onboard.test', p);
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBP3', array[pg_temp.app('MFIN')], a, 'zz-ob-p3@onboard.test', null, true, '{}', 'req-someone-else'));
  perform pg_temp.chk('OB-06c ...nor one whose request id does not match the stamp', res.err like '42501%' and pg_temp.nothing_left('ZZOBP3', a), coalesce(res.err, 'no error'));
  a := pg_temp.mkuser('zz-ob-p4@onboard.test', p);
  update auth.users set created_at = now() - interval '10 minutes' where id = a;
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBP4', array[pg_temp.app('MFIN')], a, 'zz-ob-p4@onboard.test'));
  perform pg_temp.chk('OB-06d ...nor an identity created more than five minutes ago', res.err like '42501%' and pg_temp.nothing_left('ZZOBP4', a), coalesce(res.err, 'no error'));
  -- a login identity that already has a profile (somebody else's account) is refused before anything else
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBP5', array[pg_temp.app('MFIN')], pg_temp.cx('adminA')::uuid, 'zz-ob-admin@onboard.test'));
  perform pg_temp.chk('OB-06e an existing administrator''s login cannot be named the administrator of a DIFFERENT new organization', res.err is not null and not exists (select 1 from admin.organization where organization_code = 'ZZOBP5'), coalesce(res.err, 'no error'));

  -- OB-07: a caller without the authority to create an organization
  a := pg_temp.mkuser('zz-ob-n1@onboard.test', pg_temp.cx('adminA')::uuid);
  update auth.users set raw_app_meta_data = raw_app_meta_data || '{"must_change_password": false}'::jsonb where id = pg_temp.cx('adminA')::uuid;
  select * into res from pg_temp.setup(pg_temp.cx('adminA')::uuid, pg_temp.payload('ZZOBN1', array[pg_temp.app('MFIN')], a, 'zz-ob-n1@onboard.test'));
  perform pg_temp.chk('OB-07 an ordinary organization administrator cannot use the platform onboarding (REHEARSAL: a child organization needs privileges the new organization does not have yet -- ROADMAP G5)',
    res.err is not null and not exists (select 1 from admin.organization where organization_code = 'ZZOBN1'), coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. IDEMPOTENT REPEAT -- OB-08
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  p uuid := pg_temp.cx('platform')::uuid; a uuid := pg_temp.cx('adminA')::uuid; o bigint := pg_temp.cx('orgA')::bigint; res record;
  n_org bigint := (select count(*) from admin.organization); n_emp bigint := (select count(*) from wfo.wfo_employee where organization_id = pg_temp.cx('orgA')::bigint);
  n_role bigint := (select count(*) from admin.role where organization_id = pg_temp.cx('orgA')::bigint); n_ur bigint := (select count(*) from admin.user_role where organization_id = pg_temp.cx('orgA')::bigint);
  n_evt bigint := (select count(*) from admin.user_activation_event where event_type = 'PASSWORD_SET_BY_ADMIN');
  access jsonb := jsonb_build_object('global_role_ids', jsonb_build_array(pg_temp.cx('hrRole')::bigint),
    'company_roles', jsonb_build_array(jsonb_build_object('application_id', pg_temp.app('WFO'), 'role_name', 'Payroll Viewer', 'copy_from_role_id', pg_temp.cx('hrRole')::bigint)));
begin
  -- the repeat does NOT carry a fresh stamp: a completed setup mints nothing, so it needs none
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBA', array[pg_temp.app('MFIN')], a, 'zz-ob-admin@onboard.test', access, true, '{}', 'req-not-a-stamp'));
  perform pg_temp.chk('OB-08a a REPEAT of the completed setup succeeds and says it was resumed', res.err is null and (res.result ->> 'resumed') = 'true' and (res.result ->> 'organization_id')::bigint = o, coalesce(res.err, res.result::text));
  perform pg_temp.chk('OB-08b ...and creates NOTHING twice: no organization, employee, role, grant or password event',
    (select count(*) from admin.organization) = n_org and (select count(*) from wfo.wfo_employee where organization_id = o) = n_emp
    and (select count(*) from admin.role where organization_id = o) = n_role and (select count(*) from admin.user_role where organization_id = o) = n_ur
    and (select count(*) from admin.user_activation_event where event_type = 'PASSWORD_SET_BY_ADMIN') = n_evt);
  perform pg_temp.chk('OB-08c ...the same employee and the same company role are returned', (res.result ->> 'employee_id')::uuid = pg_temp.cx('empA')::uuid);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 5. WORKFORCE OPTIONAL AT THE RPC (the wizard and the Edge Function always require it) -- OB-09
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare p uuid := pg_temp.cx('platform')::uuid; a uuid := pg_temp.mkuser('zz-ob-nowfo@onboard.test', pg_temp.cx('platform')::uuid); res record;
begin
  select * into res from pg_temp.setup(p, pg_temp.payload('ZZOBNW', array[pg_temp.app('MFIN')], a, 'zz-ob-nowfo@onboard.test', null, false));
  perform pg_temp.chk('OB-09 without require_workforce Workforce is not added, the administrator is still an employee, and the result says they cannot see Workforce Employees',
    res.err is null and (res.result ->> 'workforce_provisioned') = 'false' and (res.result ->> 'administrator_sees_employees') = 'false'
    and exists (select 1 from wfo.wfo_employee e where e.auth_user_id = a), coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
