-- Druthion One -- behaviour suite for migration 20260930290000 (Workforce rows are visible ONLY in the caller's ACTIVE organization).
--
-- ⚠️ NEVER EXECUTED. Written against the migrations' source, not against a database, and only syntax-checked (pglast). Steps marked "REHEARSAL:"
--    are guesses that the first run will confirm or correct. A failing check is a finding to triage -- but NONE may be deleted to make a run green.
--
-- WHERE TO RUN: the RESTORED COPY of live DruthionOne used for the rehearsal, AFTER 230000 ... 290000 have been applied. Never against production.
-- It creates real rows and ROLLS EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/foundation_org_scope_290000_test.sql      (through the reh() guard)
--
-- THE SCENARIO THAT MATTERS: one login (`dual`) is an organization administrator in BOTH organization A and organization B. Before 290000 the
-- policies admitted every row of both organizations whichever was active; the screens hid the other one. Here the DATABASE must refuse it.
--
-- CASE IDs preserve the original ORG-01..10 meanings recorded in docs/WFO-FOUNDATION-TEST-MATRIX.md. ORG-07 and ORG-09 have frontend tests;
-- cross-organization RPC checks in foundation_employee_profile_300000_test.sql add coverage to ORG-10.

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
-- originally omitted it entirely (a pre-existing gap, found and fixed against the live database in onboarding_provisioning_test.sql; any
-- active city, and its own state/country, will do).
create function pg_temp.geo() returns table(country_id bigint, state_id bigint, city_id bigint) language sql as $$
  select s.country_id, s.state_id, c.city_id from admin.city c join admin.state s on s.state_id = c.state_id
  where c.status = true and s.status = true order by c.city_id limit 1
$$;

create function pg_temp.setup_payload(p_code text, p_apps bigint[], p_admin uuid, p_email text) returns jsonb language sql as $$
  select jsonb_build_object(
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'Org Scope Test ' || p_code,
                                       'type', 'OPERATING_ENTITY', 'country_id', g.country_id, 'state_id', g.state_id, 'city_id', g.city_id,
                                       'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
    'application_ids', to_jsonb(p_apps),
    'admin', jsonb_build_object('auth_user_id', p_admin, 'login_email', p_email, 'invitation_email', p_email, 'request_id', 'req-' || lower(p_email),
                                'display_name', 'Admin ' || p_code, 'first_name', 'Admin', 'last_name', p_code,
      'employee', jsonb_build_object('first_name', 'Admin', 'last_name', p_code, 'work_email', p_email, 'title', 'Organization Administrator',
                                     'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))
  from pg_temp.geo() g
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES: organizations A, B (hub + MFIN + WFO) and C (hub ONLY); their administrators; and `dual`, an administrator of BOTH A and B
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_admin uuid; oa bigint; ob bigint; oc bigint; res record; v_wfo bigint := pg_temp.app('WFO');
  v_dual uuid; v_dual_profile bigint; v_wfo_admin_role bigint;
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  insert into _ctx values ('platform', v_admin::text), ('adminA', pg_temp.mkuser_for('zz-osa-admin@orgscope.test', v_admin)::text), ('adminB', pg_temp.mkuser_for('zz-osb-admin@orgscope.test', v_admin)::text),
    ('adminC', pg_temp.mkuser_for('zz-osc-admin@orgscope.test', v_admin)::text);

  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZOSA', array[pg_temp.app('MFIN'), v_wfo], pg_temp.cx('adminA')::uuid, 'zz-osa-admin@orgscope.test')));
  oa := (res.result ->> 'organization_id')::bigint;
  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZOSB', array[pg_temp.app('MFIN'), v_wfo], pg_temp.cx('adminB')::uuid, 'zz-osb-admin@orgscope.test')));
  ob := (res.result ->> 'organization_id')::bigint;
  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZOSC', '{}', pg_temp.cx('adminC')::uuid, 'zz-osc-admin@orgscope.test')));
  oc := (res.result ->> 'organization_id')::bigint;
  -- These administrators have completed the required first-password change before the organization-isolation journey starts.
  update auth.users set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb) || '{"must_change_password":false}'::jsonb
  where id in (pg_temp.cx('adminA')::uuid, pg_temp.cx('adminB')::uuid, pg_temp.cx('adminC')::uuid);
  perform pg_temp.chk('ORG-01 Organization A exists (with B and hub-only C as isolation controls)', oa is not null and ob is not null and oc is not null, coalesce(res.err, ''));
  insert into _ctx values ('orgA', oa::text), ('orgB', ob::text), ('orgC', oc::text);
  perform pg_temp.chk('ORG-02 WFO is enabled for Organization A and not for the hub-only control organization C',
    admin.fn_effective_organization_application(oa, v_wfo) and not admin.fn_effective_organization_application(oc, v_wfo));

  -- `dual`: A's administrator is ALSO a member of B holding B's Workforce administrator role. REHEARSAL: fn_assign_access needs the platform administrator to
  -- hold ACCESS_ASSIGNMENTS in B (a platform ADMIN holds every interface); membership is written directly (the compat FK still needs the profile id).
  v_dual := pg_temp.cx('adminA')::uuid;
  v_dual_profile := admin.fn_legacy_user_id_for(v_dual);
  select r.role_id into v_wfo_admin_role from admin.role r join admin.application a on a.default_admin_role_code = r.role_code where a.application_code = 'WFO' and r.organization_id is null;
  insert into admin.user_organization (user_id, auth_user_id, organization_id, is_primary, status) values (v_dual_profile, v_dual, ob, false, true)
    on conflict do nothing;
  select * into res from pg_temp.run(v_admin, format('select admin.fn_assign_access(array[%s]::bigint[], array[%s]::bigint[], %s)', v_dual_profile, ob, v_wfo_admin_role));
  perform pg_temp.chk('ORG-03 / ORG-04 an existing platform identity is added to B and its WFO role materializes interface grants', res.err is null
    and exists (select 1 from admin.user_role ur where ur.auth_user_id = v_dual and ur.organization_id = ob and ur.status), coalesce(res.err, ''));
  perform pg_temp.chk('ORG-04 effective WFO interfaces are generated from the assigned role',
    exists (select 1 from admin.fn_effective_interface_privileges(v_dual, ob) fp join admin.application_interface ai on ai.interface_id = fp.interface_id where ai.application_id = v_wfo));
  perform pg_temp.chk('ORG-05 B''s administrator is permitted only its own organization membership',
    (select count(*) from admin.user_organization where auth_user_id = pg_temp.cx('adminB')::uuid and status) = 1
    and exists (select 1 from admin.user_organization where auth_user_id = pg_temp.cx('adminB')::uuid and organization_id = ob and status));
  perform pg_temp.chk('ORG-06 the B-side WFO member receives granted WFO interfaces but no ungranted MFIN interfaces',
    exists (select 1 from admin.fn_effective_interface_privileges(v_dual, ob) fp join admin.application_interface ai on ai.interface_id = fp.interface_id where ai.application_id = v_wfo)
    and not exists (select 1 from admin.fn_effective_interface_privileges(v_dual, ob) fp join admin.application_interface ai on ai.interface_id = fp.interface_id where ai.application_id = pg_temp.app('MFIN')));

  -- one employee in each organization, created by that organization's own administrator
  select * into res from pg_temp.run(pg_temp.cx('adminA')::uuid, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object('employee', jsonb_build_object('first_name', 'Al', 'last_name', 'InA', 'work_email', 'zz-os-al@orgscope.test', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date), 'login', jsonb_build_object('mode', 'none'), 'access', '[]'::jsonb)));
  insert into _ctx values ('empA', res.result ->> 'employee_id');
  select * into res from pg_temp.run(pg_temp.cx('adminB')::uuid, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object('employee', jsonb_build_object('first_name', 'Bea', 'last_name', 'InB', 'work_email', 'zz-os-bea@orgscope.test', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date), 'login', jsonb_build_object('mode', 'none'), 'access', '[]'::jsonb)));
  insert into _ctx values ('empB', res.result ->> 'employee_id');
  perform pg_temp.chk('0.4 one employee exists in A and one in B', pg_temp.cx('empA') is not null and pg_temp.cx('empB') is not null and pg_temp.cx('empA') <> pg_temp.cx('empB'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. SUPPORTING INVARIANT -- the active organization is SERVER-DERIVED and never a request parameter
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  d uuid := pg_temp.cx('adminA')::uuid; oa bigint := pg_temp.cx('orgA')::bigint; ob bigint := pg_temp.cx('orgB')::bigint; res record; v_src text;
begin
  select * into res from pg_temp.run(d, 'select to_jsonb(admin.fn_caller_organization_id())');
  perform pg_temp.chk('SCOPE-01a the active organization of `dual` is its primary organization A, derived from the session with no argument',
    res.err is null and res.result = to_jsonb(oa) and (select pronargs from pg_proc where oid = 'admin.fn_caller_organization_id()'::regprocedure) = 0, coalesce(res.err, res.result::text));
  select p.prosrc into v_src from pg_proc p where p.oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure;
  perform pg_temp.chk('SCOPE-01b the provisioning RPC reads NO organization from its payload', v_src !~ 'p_payload[^;]*''organization_id''');
  -- a payload that NAMES organization B is ignored: the employee lands in the caller's ACTIVE organization (A)
  select * into res from pg_temp.run(d, format('select wfo.fn_provision_employee(%L::jsonb)', jsonb_build_object('organization_id', ob,
    'employee', jsonb_build_object('first_name', 'Nia', 'last_name', 'Named', 'work_email', 'zz-os-named@orgscope.test', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date, 'organization_id', ob),
    'login', jsonb_build_object('mode', 'none'), 'access', '[]'::jsonb)));
  perform pg_temp.chk('SCOPE-01c a payload naming organization B still creates the employee in the ACTIVE organization A, never in B',
    res.err is null and exists (select 1 from wfo.wfo_employee e where e.work_email = 'zz-os-named@orgscope.test' and e.organization_id = oa)
    and not exists (select 1 from wfo.wfo_employee e where e.work_email = 'zz-os-named@orgscope.test' and e.organization_id = ob), coalesce(res.err, ''));
  -- The browser cannot MOVE its own scope by writing the table that holds it. Only admin.fn_switch_organization (which re-validates
  -- membership) changes admin.user_context; a direct UPDATE / DELETE by the signed-in user is refused or matches no row.
  select * into res from pg_temp.run(d, format('with u as (update admin.user_context set active_organization_id = %s where auth_user_id = %L::uuid returning 1) select to_jsonb(count(*)) from u', ob, d));
  perform pg_temp.chk('SCOPE-01d a DIRECT update of admin.user_context.active_organization_id by the signed-in user changes no row (refused, or zero rows)',
    res.err like '42501%' or (res.err is null and (res.result #>> '{}')::int = 0), coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, format('with x as (delete from admin.user_context where auth_user_id = %L::uuid returning 1) select to_jsonb(count(*)) from x', d));
  perform pg_temp.chk('SCOPE-01e nor can they delete their context row', res.err like '42501%' or (res.err is null and (res.result #>> '{}')::int = 0), coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, 'select to_jsonb(admin.fn_caller_organization_id())');
  perform pg_temp.chk('SCOPE-01f the active organization is still the server-derived A', res.err is null and res.result = to_jsonb(oa), coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. SUPPORTING INVARIANTS -- switching is membership-validated; an unprovisioned application gives no privilege
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  b uuid := pg_temp.cx('adminB')::uuid; c uuid := pg_temp.cx('adminC')::uuid; oa bigint := pg_temp.cx('orgA')::bigint; oc bigint := pg_temp.cx('orgC')::bigint; ob bigint := pg_temp.cx('orgB')::bigint; res record;
begin
  select * into res from pg_temp.run(b, format('select to_jsonb(true) from (select admin.fn_switch_organization(%s)) s', oa));
  perform pg_temp.chk('SCOPE-02a an administrator of B cannot switch to organization A, where they hold no membership', res.err is not null and res.err ~ 'not a member', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(b, 'select to_jsonb(admin.fn_caller_organization_id())');
  perform pg_temp.chk('SCOPE-02b B''s administrator''s active organization is still B', res.err is null and res.result = to_jsonb(ob), coalesce(res.err, res.result::text));

  perform pg_temp.chk('ORG-02.1 an organization with only the hub gives its administrator NO Workforce or MFIN interface privilege',
    not exists (select 1 from admin.fn_effective_interface_privileges(c, oc) fp join admin.application_interface ai on ai.interface_id = fp.interface_id
                 where ai.application_id in (pg_temp.app('WFO'), pg_temp.app('MFIN'))));
  select * into res from pg_temp.run(c, 'select to_jsonb(wfo.fn_can_provision_employee(false))');
  perform pg_temp.chk('ORG-02.2 it cannot create an employee because WFO is not enabled', res.err is null and res.result = 'false'::jsonb, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. ORG-08 / ORG-10 -- switching works, and THE DATABASE keeps a multi-organization member inside the active organization
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  d uuid := pg_temp.cx('adminA')::uuid; oa bigint := pg_temp.cx('orgA')::bigint; ob bigint := pg_temp.cx('orgB')::bigint;
  ea text := pg_temp.cx('empA'); eb text := pg_temp.cx('empB'); res record;
  cnt text := 'select to_jsonb(count(*)) from wfo.wfo_employee where organization_id = %s';
begin
  -- control: B's own administrator sees B's employee (so the zero below is the rule, not an empty fixture)
  select * into res from pg_temp.run(pg_temp.cx('adminB')::uuid, format(cnt, ob));
  perform pg_temp.chk('ORG-10.0 control: B''s own administrator reads B''s employees', res.err is null and (res.result #>> '{}')::int >= 2, coalesce(res.err, res.result::text));

  -- active organization A (dual's primary)
  select * into res from pg_temp.run(d, format(cnt, oa));
  perform pg_temp.chk('ORG-10a `dual`, active in A, reads A''s employees', res.err is null and (res.result #>> '{}')::int >= 2, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, format(cnt, ob));
  perform pg_temp.chk('ORG-10b it reads ZERO of B''s employees, although it is B''s Workforce administrator too (restrictive active_organization_only)', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, 'select to_jsonb(count(*)) from wfo.wfo_employee');
  perform pg_temp.chk('ORG-10c an UNFILTERED read returns only A''s rows', res.err is null and (res.result #>> '{}')::int = (select count(*) from wfo.wfo_employee where organization_id = oa), coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, format('select to_jsonb(count(*)) from wfo.wfo_employee where employee_id = %L::uuid', eb));
  perform pg_temp.chk('ORG-10d asking for B''s employee BY ID returns nothing', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));

  -- ORG-10: writes
  select * into res from pg_temp.run(d, format('with i as (insert into wfo.wfo_department (organization_id, department_code, department_name, status) values (%s, %L, %L, true) returning 1) select to_jsonb(count(*)) from i', ob, 'ZZ-OS-B', 'Cross Org'));
  perform pg_temp.chk('ORG-10e `dual`, active in A, cannot INSERT a department into B: refused by row security', res.err like '42501%', coalesce(res.err, 'no error'));
  select * into res from pg_temp.run(d, format('with u as (update wfo.wfo_employee set title = %L where employee_id = %L::uuid returning 1) select to_jsonb(count(*)) from u', 'hijack', eb));
  perform pg_temp.chk('ORG-10f it cannot UPDATE B''s employee: zero rows are visible to change', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, format('with x as (delete from wfo.wfo_employee where employee_id = %L::uuid returning 1) select to_jsonb(count(*)) from x', eb));
  perform pg_temp.chk('ORG-10g it cannot DELETE the B employee', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  perform pg_temp.chk('ORG-10h nothing in B changed', not exists (select 1 from wfo.wfo_department where department_code = 'ZZ-OS-B') and not exists (select 1 from wfo.wfo_employee where title = 'hijack')
    and exists (select 1 from wfo.wfo_employee where employee_id = eb::uuid));
  -- a write INTO the active organization still works (the restriction narrows, it does not block)
  select * into res from pg_temp.run(d, format('with i as (insert into wfo.wfo_department (organization_id, department_code, department_name, status) values (%s, %L, %L, true) returning 1) select to_jsonb(count(*)) from i', oa, 'ZZ-OS-A', 'Own Org'));
  perform pg_temp.chk('ORG-10i control: `dual` CAN insert a department into the ACTIVE organization A (REHEARSAL: needs WFO_DEPARTMENTS CREATE)', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));

  -- ORG-08: switching moves the scope, in both directions, immediately
  select * into res from pg_temp.run(d, format('select to_jsonb(true) from (select admin.fn_switch_organization(%s)) s', ob));
  perform pg_temp.chk('ORG-08a `dual` switches to B (a member, holding B''s administrator role)', res.err is null, coalesce(res.err, ''));
  select * into res from pg_temp.run(d, format(cnt, ob));
  perform pg_temp.chk('ORG-08b now active in B: B''s employees are readable', res.err is null and (res.result #>> '{}')::int >= 2, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, format(cnt, oa));
  perform pg_temp.chk('ORG-08c A''s employees are no longer in the active scope', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, format('select to_jsonb(true) from (select admin.fn_switch_organization(%s)) s', oa));
  select * into res from pg_temp.run(d, format(cnt, ob));
  perform pg_temp.chk('ORG-08d switching back to A withdraws B again', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. ORG-10 -- COVERAGE: every row-secured wfo table with an organization_id carries the policy; the rest are LISTED
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_missing text; v_uncovered text; v_n integer;
begin
  select string_agg(n.nspname || '.' || c.relname, ', ') into v_missing
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'wfo' and c.relkind in ('r', 'p') and c.relrowsecurity
    and exists (select 1 from pg_attribute a where a.attrelid = c.oid and a.attname = 'organization_id' and a.attnum > 0 and not a.attisdropped)
    and not exists (select 1 from pg_policies p where p.schemaname = n.nspname and p.tablename = c.relname and p.policyname = 'active_organization_only' and p.permissive = 'RESTRICTIVE');
  perform pg_temp.chk('ORG-10a EVERY row-secured wfo table that has an organization_id carries the RESTRICTIVE active_organization_only policy', v_missing is null, coalesce('missing on: ' || v_missing, ''));

  select count(*), string_agg(c.relname || case when not c.relrowsecurity then ' (row security OFF)' else ' (no organization_id)' end, ', ' order by c.relname)
    into v_n, v_uncovered
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'wfo' and c.relkind in ('r', 'p')
    and not (c.relrowsecurity and exists (select 1 from pg_attribute a where a.attrelid = c.oid and a.attname = 'organization_id' and a.attnum > 0 and not a.attisdropped));
  perform pg_temp.chk('INFO ORG-10b wfo tables NOT covered by the policy: ' || v_n || ' -- review each: it is either reachable only through a covered parent, or it is a gap', true, left(coalesce(v_uncovered, 'none'), 1800));

  perform pg_temp.chk('ORG-10c the policy is RESTRICTIVE, for ALL commands, role authenticated, and calls admin.fn_caller_organization_id()',
    not exists (select 1 from pg_policies p where p.policyname = 'active_organization_only' and p.schemaname = 'wfo'
                and not (p.permissive = 'RESTRICTIVE' and p.cmd = 'ALL' and 'authenticated' = any (p.roles) and p.qual like '%fn_caller_organization_id%' and p.with_check like '%fn_caller_organization_id%')));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
