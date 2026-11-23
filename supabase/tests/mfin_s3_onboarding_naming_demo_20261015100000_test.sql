-- Behaviour suite for 20261014100000 (onboarding templates, Money In/Out naming, demo-data marker).
-- ⚠️ NEVER EXECUTED. Written against the migration source, syntax-checked only (pglast). NOT run against live.
-- WHERE TO RUN: a restored copy of live, AFTER 20261014100000 has been applied. Rolls everything back at the end.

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
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'MFin S3 Test ' || p_code,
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
-- 0. FIXTURES: one organization provisioned with each template.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_admin uuid; oa bigint; ob bigint; res record; v_mfin bigint := pg_temp.app('MFIN');
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  insert into _ctx values ('platform', v_admin::text),
    ('adminBlank', pg_temp.mkuser_for('zz-s3-blank-admin@s3test.test', v_admin)::text),
    ('adminConsulting', pg_temp.mkuser_for('zz-s3-consulting-admin@s3test.test', v_admin)::text);

  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZS3BLANK', array[v_mfin], pg_temp.cx('adminBlank')::uuid, 'zz-s3-blank-admin@s3test.test')));
  oa := (res.result ->> 'organization_id')::bigint;
  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZS3CONS', array[v_mfin], pg_temp.cx('adminConsulting')::uuid, 'zz-s3-consulting-admin@s3test.test')));
  ob := (res.result ->> 'organization_id')::bigint;
  update auth.users set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb) || '{"must_change_password":false}'::jsonb
  where id in (pg_temp.cx('adminBlank')::uuid, pg_temp.cx('adminConsulting')::uuid);
  perform pg_temp.chk('ORG-01 both organizations exist, MFIN-enabled', oa is not null and ob is not null, coalesce(res.err, ''));
  insert into _ctx values ('orgBlank', oa::text), ('orgConsulting', ob::text);

  select * into res from pg_temp.run(pg_temp.cx('adminBlank')::uuid, format('select mfin.fn_mfin_setup_organization(%L)', 'BLANK'));
  perform pg_temp.chk('S3C-01 BLANK template provisions without error', res.err is null, coalesce(res.err, ''));
  select * into res from pg_temp.run(pg_temp.cx('adminConsulting')::uuid, format('select mfin.fn_mfin_setup_organization(%L)', 'SIMPLE_IT_CONSULTING'));
  perform pg_temp.chk('S3C-02 SIMPLE_IT_CONSULTING template provisions without error', res.err is null, coalesce(res.err, ''));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. PART C -- template shape: BLANK has no service items and no REVENUE/COST/EXPENSE accounts; CONSULTING has both.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare oa bigint := pg_temp.cx('orgBlank')::bigint; ob bigint := pg_temp.cx('orgConsulting')::bigint;
begin
  perform pg_temp.chk('S3C-03 BLANK chart has zero REVENUE/COST/EXPENSE accounts',
    not exists (select 1 from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
                where c.organization_id = oa and a.account_type_code in ('REVENUE','COST','EXPENSE')));
  perform pg_temp.chk('S3C-04 BLANK chart has at least one ASSET/LIABILITY/EQUITY account (the foundation)',
    exists (select 1 from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
            where c.organization_id = oa and a.account_type_code in ('ASSET','LIABILITY','EQUITY')));
  perform pg_temp.chk('S3C-05 BLANK organization has zero service items',
    not exists (select 1 from mfin.service_item si join mfin.chart_of_accounts c on c.id = si.chart_of_accounts_id where c.organization_id = oa));
  perform pg_temp.chk('S3C-06 CONSULTING organization has service items (the 12 services)',
    (select count(*) from mfin.service_item si join mfin.chart_of_accounts c on c.id = si.chart_of_accounts_id where c.organization_id = ob) > 0);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. CLEAN-ORGANIZATION PROBE: a freshly provisioned BLANK org is zero on every count and every opening report.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare oa bigint := pg_temp.cx('orgBlank')::bigint; v_probe jsonb;
begin
  select mfin.fn_mfin_clean_organization_probe(oa) into v_probe;
  perform pg_temp.chk('S3D-01 clean-organization probe: zero customers/vendors/invoices/bills/payments/receipts/journals',
    coalesce((v_probe->>'customers')::int,-1) = 0 and coalesce((v_probe->>'vendors')::int,-1) = 0
    and coalesce((v_probe->>'invoices')::int,-1) = 0 and coalesce((v_probe->>'bills')::int,-1) = 0
    and coalesce((v_probe->>'payments')::int,-1) = 0 and coalesce((v_probe->>'receipts')::int,-1) = 0
    and coalesce((v_probe->>'journals')::int,-1) = 0, v_probe::text);
  perform pg_temp.chk('S3D-02 clean-organization probe: zero rows across all five opening reports',
    coalesce((v_probe->>'report_rows_total')::int, -1) = 0, v_probe::text);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. PART D -- is_demo defaults false everywhere; the purge RPC is platform-admin only.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare res record;
begin
  perform pg_temp.chk('S3D-03 is_demo defaults false on a freshly created customer',
    not exists (select 1 from mfin.customer where is_demo));

  -- An organization admin (not a platform administrator) must be refused.
  select * into res from pg_temp.run(pg_temp.cx('adminBlank')::uuid, format('select mfin.fn_mfin_purge_demo_data(%s)', pg_temp.cx('orgConsulting')));
  perform pg_temp.chk('S3D-04 fn_mfin_purge_demo_data refuses an organization administrator', res.err is not null, coalesce(res.err, 'no error'));

  -- A platform administrator may call it; against an org with zero is_demo rows, it removes nothing.
  select * into res from pg_temp.run(pg_temp.cx('platform')::uuid, format('select mfin.fn_mfin_purge_demo_data(%s)', pg_temp.cx('orgBlank')));
  perform pg_temp.chk('S3D-05 fn_mfin_purge_demo_data, run by a platform administrator, succeeds and removes zero rows from a clean org',
    res.err is null and (res.result->>'customersRemoved')::int = 0 and (res.result->>'invoicesRemoved')::int = 0, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. PART A (DATA ONLY) -- the Money In/Out navigation labels now match what each screen already shows.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_bad text;
begin
  select string_agg(ai.interface_code || '=' || ai.interface_name, ', ') into v_bad
  from admin.application_interface ai join admin.application a on a.application_id = ai.application_id
  where a.application_code = 'MFIN' and ai.interface_code in ('MFIN_MI_RECEIPT','MFIN_MO_PAYMENT','MFIN_MO_RECEIPT')
    and ai.interface_name not in ('Receipts','Vendor Payments','Remittances');
  perform pg_temp.chk('S3A-01 Money In/Out interface rows carry the corrected labels', v_bad is null, coalesce('wrong: ' || v_bad, ''));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
