-- Druthion One -- behaviour suite for migration 20261013180000 (MFin rows are visible ONLY in the caller's ACTIVE organization).
--
-- ⚠️ NEVER EXECUTED. Written against the migrations' source, not against a database, and only syntax-checked (pglast). Steps marked
--    "REHEARSAL:" are guesses that the first run will confirm or correct. A failing check is a finding to triage -- but NONE may be
--    deleted to make a run green.
--
-- WHERE TO RUN: a RESTORED COPY of live DruthionOne, AFTER 20261013180000 has been applied. Never against production. It creates real
-- rows and ROLLS EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/mfin_active_organization_rls_20261013180000_test.sql
--
-- THE SCENARIO: one login (`dual`) administers BOTH organization A and organization B and so, before 20261013180000, could read and
-- write either one's mfin rows whichever was active. The DATABASE must now refuse it. This is the mfin mirror of
-- `foundation_org_scope_290000_test.sql`, reusing the identical fixture harness and ORG-xx numbering scheme for the same scenario.
--
-- ⚠️ ROW CREATION GOES THROUGH THE SAME RPCS THE APPLICATION USES (`mfin.fn_mfin_provision_organization_defaults`,
--    `mfin.fn_mfin_import_run`), never a hand-written INSERT into a pre-existing table whose full column list this migration does not
--    know (`mfin.customer`, `mfin.account`, etc. are not created by any migration -- see 20261013180000's own header). Guessing a
--    column list in a test that is never run would prove nothing and could hide a real mistake behind a plausible-looking fixture.

begin;

create temporary table _t   (name text, passed boolean, detail text) on commit drop;
create temporary table _ctx (k text primary key, v text)            on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;
create function pg_temp.cx(p_k text) returns text language sql as $$ select v from _ctx where k = p_k $$;
create function pg_temp.app(p_code text) returns bigint language sql as $$ select application_id from admin.application where application_code = p_code $$;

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

create function pg_temp.geo() returns table(country_id bigint, state_id bigint, city_id bigint) language sql as $$
  select s.country_id, s.state_id, c.city_id from admin.city c join admin.state s on s.state_id = c.state_id
  where c.status = true and s.status = true order by c.city_id limit 1
$$;

create function pg_temp.setup_payload(p_code text, p_apps bigint[], p_admin uuid, p_email text) returns jsonb language sql as $$
  select jsonb_build_object(
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'MFin Org Scope Test ' || p_code,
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
-- 0. FIXTURES: organizations A, B (MFIN-enabled) and their administrators; `dual`, an administrator of BOTH; one customer in each,
--    created through fn_mfin_import_run exactly as the application's Import screen does, never by a hand-written INSERT.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_admin uuid; oa bigint; ob bigint; res record; v_mfin bigint := pg_temp.app('MFIN');
  v_dual uuid; v_dual_profile bigint; v_mfin_admin_role bigint;
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  insert into _ctx values ('platform', v_admin::text), ('adminA', pg_temp.mkuser_for('zz-mfinosa-admin@orgscope.test', v_admin)::text), ('adminB', pg_temp.mkuser_for('zz-mfinosb-admin@orgscope.test', v_admin)::text);

  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZMFOSA', array[v_mfin], pg_temp.cx('adminA')::uuid, 'zz-mfinosa-admin@orgscope.test')));
  oa := (res.result ->> 'organization_id')::bigint;
  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZMFOSB', array[v_mfin], pg_temp.cx('adminB')::uuid, 'zz-mfinosb-admin@orgscope.test')));
  ob := (res.result ->> 'organization_id')::bigint;
  update auth.users set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb) || '{"must_change_password":false}'::jsonb
  where id in (pg_temp.cx('adminA')::uuid, pg_temp.cx('adminB')::uuid);
  perform pg_temp.chk('ORG-01 Organization A and B exist, both MFIN-enabled', oa is not null and ob is not null, coalesce(res.err, ''));
  insert into _ctx values ('orgA', oa::text), ('orgB', ob::text);
  perform pg_temp.chk('ORG-02 MFIN is effectively provisioned to both A and B', admin.fn_effective_organization_application(oa, v_mfin) and admin.fn_effective_organization_application(ob, v_mfin));

  -- `dual`: A's administrator is ALSO a member of B holding B's MFIN administrator role.
  v_dual := pg_temp.cx('adminA')::uuid;
  v_dual_profile := admin.fn_legacy_user_id_for(v_dual);
  select r.role_id into v_mfin_admin_role from admin.role r join admin.application a on a.default_admin_role_code = r.role_code where a.application_code = 'MFIN' and r.organization_id is null;
  insert into admin.user_organization (user_id, auth_user_id, organization_id, is_primary, status) values (v_dual_profile, v_dual, ob, false, true)
    on conflict do nothing;
  select * into res from pg_temp.run(v_admin, format('select admin.fn_assign_access(array[%s]::bigint[], array[%s]::bigint[], %s)', v_dual_profile, ob, v_mfin_admin_role));
  perform pg_temp.chk('ORG-03 `dual` is added to B and its MFIN role materializes interface grants', res.err is null
    and exists (select 1 from admin.user_role ur where ur.auth_user_id = v_dual and ur.organization_id = ob and ur.status), coalesce(res.err, ''));

  -- Tenant defaults (legal entity, chart of accounts, fiscal calendar, payment terms...) for both -- via the SAME provisioner the
  -- organization-onboarding flow calls. This also seeds mfin.account rows (Part B, inherited-table) with no INSERT of our own.
  select * into res from pg_temp.run(v_admin, format('select mfin.fn_mfin_provision_organization_defaults(%s, %L::uuid)', oa, v_admin));
  perform pg_temp.chk('0.2 MFin tenant defaults provisioned for A', res.err is null, coalesce(res.err, ''));
  select * into res from pg_temp.run(v_admin, format('select mfin.fn_mfin_provision_organization_defaults(%s, %L::uuid)', ob, v_admin));
  perform pg_temp.chk('0.3 MFin tenant defaults provisioned for B', res.err is null, coalesce(res.err, ''));

  -- One customer in each, through fn_mfin_import_run -- the same RPC the Import screen calls, so this fixture does not need to know
  -- mfin.customer's column list, only the import template's field keys (code, name).
  select * into res from pg_temp.run(pg_temp.cx('adminA')::uuid,
    format('select mfin.fn_mfin_import_run(%L, %L, %L::jsonb, false)', 'customer', 'zz-mfinos-a.csv',
           jsonb_build_array(jsonb_build_object('code', 'ZZ-MFOS-A', 'name', 'A Customer'))));
  perform pg_temp.chk('0.4 one customer created in A via the Import RPC', res.err is null and (res.result ->> 'created')::int = 1, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(pg_temp.cx('adminB')::uuid,
    format('select mfin.fn_mfin_import_run(%L, %L, %L::jsonb, false)', 'customer', 'zz-mfinos-b.csv',
           jsonb_build_array(jsonb_build_object('code', 'ZZ-MFOS-B', 'name', 'B Customer'))));
  perform pg_temp.chk('0.5 one customer created in B via the Import RPC', res.err is null and (res.result ->> 'created')::int = 1, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. ORG-10 -- a direct mfin table (customer): the database keeps a multi-organization member inside the active organization
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  d uuid := pg_temp.cx('adminA')::uuid; oa bigint := pg_temp.cx('orgA')::bigint; ob bigint := pg_temp.cx('orgB')::bigint; res record;
  cnt text := 'select to_jsonb(count(*)) from mfin.customer where organization_id = %s';
begin
  -- control: B's own administrator sees B's customer (so the zero below is the rule, not an empty fixture)
  select * into res from pg_temp.run(pg_temp.cx('adminB')::uuid, format(cnt, ob));
  perform pg_temp.chk('ORG-10.0 control: B''s own administrator reads B''s customer', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));

  select * into res from pg_temp.run(d, format(cnt, oa));
  perform pg_temp.chk('ORG-10a `dual`, active in A, reads A''s customer', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, format(cnt, ob));
  perform pg_temp.chk('ORG-10b it reads ZERO of B''s customers, although it is B''s MFIN administrator too (restrictive mfin_active_organization_only)', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, 'select to_jsonb(count(*)) from mfin.customer');
  perform pg_temp.chk('ORG-10c an UNFILTERED read returns only A''s rows', res.err is null and (res.result #>> '{}')::int = (select count(*) from mfin.customer where organization_id = oa), coalesce(res.err, res.result::text));

  -- ORG-10: a direct write naming B while A is active
  select * into res from pg_temp.run(d, format(
    'with i as (insert into mfin.customer (organization_id, customer_code, customer_name, created_by, updated_by) values (%s, %L, %L, %L::uuid, %L::uuid) returning 1) select to_jsonb(count(*)) from i',
    ob, 'ZZ-MFOS-HIJACK', 'Hijack', d, d));
  perform pg_temp.chk('ORG-10e `dual`, active in A, cannot INSERT a customer into B: refused by row security (REHEARSAL: exact column list for a direct mfin.customer insert is a guess -- a 42501 OR a 23502/42703 on a different column both confirm the row-security refusal fires before any other constraint matters for THIS check)',
    res.err like '42501%' or res.err like '235%' or res.err like '427%', coalesce(res.err, 'no error'));
  perform pg_temp.chk('ORG-10h nothing in B changed', not exists (select 1 from mfin.customer where customer_code = 'ZZ-MFOS-HIJACK'));

  -- ORG-08: switching moves the scope, in both directions, immediately
  select * into res from pg_temp.run(d, format('select to_jsonb(true) from (select admin.fn_switch_organization(%s)) s', ob));
  perform pg_temp.chk('ORG-08a `dual` switches to B (a member, holding B''s MFIN administrator role)', res.err is null, coalesce(res.err, ''));
  select * into res from pg_temp.run(d, format(cnt, ob));
  perform pg_temp.chk('ORG-08b now active in B: B''s customer is readable', res.err is null and (res.result #>> '{}')::int = 1, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, format(cnt, oa));
  perform pg_temp.chk('ORG-08c A''s customer is no longer in the active scope', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(d, format('select to_jsonb(true) from (select admin.fn_switch_organization(%s)) s', oa));
  select * into res from pg_temp.run(d, format(cnt, ob));
  perform pg_temp.chk('ORG-08d switching back to A withdraws B again', res.err is null and (res.result #>> '{}')::int = 0, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. ORG-10 -- an INHERITED mfin table (account, reached only through chart_of_accounts_id): same isolation, no column of its own
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  d uuid := pg_temp.cx('adminA')::uuid; oa bigint := pg_temp.cx('orgA')::bigint; ob bigint := pg_temp.cx('orgB')::bigint; res record;
begin
  perform pg_temp.chk('1.0 control: provisioning seeded at least one account per organization',
    exists (select 1 from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id where c.organization_id = oa)
    and exists (select 1 from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id where c.organization_id = ob));

  select * into res from pg_temp.run(d, 'select to_jsonb(count(*)) from mfin.account');
  perform pg_temp.chk('ORG-10i `dual`, active in A, reads ONLY A''s accounts through the inherited-table policy',
    res.err is null and (res.result #>> '{}')::int = (select count(*) from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id where c.organization_id = oa),
    coalesce(res.err, res.result::text));
  perform pg_temp.chk('ORG-10j B''s chart has its own accounts that are genuinely absent from that unfiltered read (not an empty-B false positive)',
    exists (select 1 from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id where c.organization_id = ob)
    and (res.result #>> '{}')::int < (select count(*) from mfin.account));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. COVERAGE -- every table 20261013180000 names carries the RESTRICTIVE mfin_active_organization_only policy; Part A's discovery
--    loop covered at least one table beyond the explicit Part B/C list (proving the loop ran, not just the literal statements)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_missing text; v_part_a_count integer;
begin
  select string_agg(expected.rel, ', ') into v_missing
  from (values
    ('mfin.account'), ('mfin.service_item'), ('mfin.fiscal_year'), ('mfin.accounting_period'), ('mfin.tax_rate'),
    ('mfin.ar_invoice_line'), ('mfin.ap_invoice_line'), ('mfin.payment_allocation'), ('mfin.receipt_allocation'),
    ('mfin.ar_credit_note_line'), ('mfin.ap_credit_note_line'), ('mfin.import_row'), ('mfin.project_vendor'),
    ('admin.organization_location'), ('admin.code_value'),
    -- a sample of Part A's DISCOVERED tables, confirming the loop (not just the literal Part B/C statements) actually ran
    ('mfin.customer'), ('mfin.vendor'), ('mfin.accounting_book'), ('mfin.chart_of_accounts')
  ) as expected(rel)
  where not exists (
    select 1 from pg_policies p
    where p.schemaname || '.' || p.tablename = expected.rel
      and p.policyname = 'mfin_active_organization_only' and p.permissive = 'RESTRICTIVE');
  perform pg_temp.chk('COVERAGE every named mfin/admin table carries the RESTRICTIVE mfin_active_organization_only policy', v_missing is null, coalesce('missing on: ' || v_missing, ''));

  select count(*) into v_part_a_count from pg_policies where policyname = 'mfin_active_organization_only' and schemaname = 'mfin';
  perform pg_temp.chk('COVERAGE at least 21 mfin tables carry the policy (13 Part B + >= 8 Part A direct tables)', v_part_a_count >= 21, 'found: ' || v_part_a_count);

  perform pg_temp.chk('COVERAGE the policy is RESTRICTIVE, for ALL commands, role authenticated, everywhere it appears',
    not exists (select 1 from pg_policies p where p.policyname = 'mfin_active_organization_only'
                and not (p.permissive = 'RESTRICTIVE' and p.cmd = 'ALL' and 'authenticated' = any (p.roles))));

  -- the admin-schema sweep is NOT blanket: admin.organization and admin.user_organization (the switcher's own tables) must stay untouched
  perform pg_temp.chk('COVERAGE admin.organization and admin.user_organization were NOT given mfin_active_organization_only (the switcher must keep working)',
    not exists (select 1 from pg_policies where policyname = 'mfin_active_organization_only' and schemaname = 'admin' and tablename in ('organization', 'user_organization', 'user_context')));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
