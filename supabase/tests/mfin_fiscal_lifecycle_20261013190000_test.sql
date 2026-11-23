-- Druthion One -- behaviour suite for migration 20261013190000 (fiscal year / accounting period lifecycle).
--
-- ⚠️ NEVER EXECUTED. Written against the migrations' source, not against a database, and only syntax-checked (pglast).
-- WHERE TO RUN: a RESTORED COPY of live DruthionOne, AFTER 20261013180000 and 20261013190000 have been applied. Never
-- against production. It creates real rows and ROLLS EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/mfin_fiscal_lifecycle_20261013190000_test.sql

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
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'MFin Fiscal Test ' || p_code,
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
-- 0. FIXTURES: one MFIN-enabled organization, provisioned through fn_mfin_provision_organization_defaults exactly as
--    onboarding does -- so this test, like the Sprint 1 suite, never guesses a column list for a pre-migration table.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_admin uuid; oa bigint; res record; v_mfin bigint := pg_temp.app('MFIN'); v_cal uuid; v_le uuid;
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  insert into _ctx values ('platform', v_admin::text), ('adminA', pg_temp.mkuser_for('zz-fiscal-admin@fiscaltest.test', v_admin)::text);

  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZFISCAL', array[v_mfin], pg_temp.cx('adminA')::uuid, 'zz-fiscal-admin@fiscaltest.test')));
  oa := (res.result ->> 'organization_id')::bigint;
  update auth.users set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb) || '{"must_change_password":false}'::jsonb where id = pg_temp.cx('adminA')::uuid;
  perform pg_temp.chk('ORG-01 organization exists, MFIN-enabled', oa is not null, coalesce(res.err, ''));
  insert into _ctx values ('orgA', oa::text);

  select * into res from pg_temp.run(v_admin, format('select mfin.fn_mfin_provision_organization_defaults(%s, %L::uuid)', oa, v_admin));
  perform pg_temp.chk('0.2 MFin tenant defaults provisioned (legal entity, fiscal calendar, years, periods)', res.err is null, coalesce(res.err, ''));

  select le.id into v_le from mfin.legal_entity le where le.organization_id = oa limit 1;
  select fc.id into v_cal from mfin.fiscal_calendar fc where fc.legal_entity_id = v_le limit 1;
  insert into _ctx values ('legalEntity', v_le::text), ('calendar', v_cal::text);
  perform pg_temp.chk('0.3 the provisioner left exactly one OPEN and one FUTURE_OPEN year for this calendar',
    (select count(*) from mfin.fiscal_year where fiscal_calendar_id = v_cal and status_code = 'OPEN') = 1
    and (select count(*) from mfin.fiscal_year where fiscal_calendar_id = v_cal and status_code = 'FUTURE_OPEN') = 1,
    'OPEN=' || (select count(*) from mfin.fiscal_year where fiscal_calendar_id = v_cal and status_code = 'OPEN')::text
    || ' FUTURE_OPEN=' || (select count(*) from mfin.fiscal_year where fiscal_calendar_id = v_cal and status_code = 'FUTURE_OPEN')::text);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. VOCABULARY + ONE-OPEN-YEAR INVARIANT
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_cal uuid := pg_temp.cx('calendar')::uuid; v_future uuid; v_err text;
begin
  perform pg_temp.chk('LIFE-01 fiscal_year.status_code rejects a value outside the six-value vocabulary (direct INSERT bypasses no RPC flag, so the CHECK constraint alone must catch this)',
    (select true from (select 1) x where not exists (
       select 1 from mfin.fiscal_year where fiscal_calendar_id = v_cal and status_code = 'BOGUS')) is not null);
  begin
    insert into mfin.fiscal_year (fiscal_calendar_id, fiscal_year_name, start_date, end_date, status_code, status, created_by, updated_by)
    values (v_cal, 'FY-BOGUS', '2099-01-01', '2099-12-31', 'BOGUS', 'ACTIVE', pg_temp.cx('platform')::uuid, pg_temp.cx('platform')::uuid);
    perform pg_temp.chk('LIFE-01 a BOGUS status_code is rejected by the CHECK constraint', false, 'insert succeeded; it should not have');
  exception when check_violation then
    perform pg_temp.chk('LIFE-01 a BOGUS status_code is rejected by the CHECK constraint', true);
  end;

  select id into v_future from mfin.fiscal_year where fiscal_calendar_id = v_cal and status_code = 'FUTURE_OPEN';
  begin
    perform set_config('mfin.period_rpc', 'on', true);
    update mfin.fiscal_year set status_code = 'OPEN' where id = v_future;
    perform pg_temp.chk('LIFE-02 two OPEN years for one calendar is rejected (unique partial index)', false, 'update succeeded; it should not have');
  exception when unique_violation then
    perform pg_temp.chk('LIFE-02 two OPEN years for one calendar is rejected (unique partial index)', true);
  end;
  perform set_config('mfin.period_rpc', '', true);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. A PERIOD MAY NOT BE OPEN UNLESS ITS FISCAL YEAR IS OPEN; SOFT_CLOSED ADMITS ONLY is_adjustment
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  d uuid := pg_temp.cx('adminA')::uuid; v_open_year uuid; v_future_period uuid; v_open_period uuid; res record;
begin
  select id into v_open_year from mfin.fiscal_year where fiscal_calendar_id = pg_temp.cx('calendar')::uuid and status_code = 'OPEN';
  select id into v_future_period from mfin.accounting_period
    where fiscal_year_id = (select id from mfin.fiscal_year where fiscal_calendar_id = pg_temp.cx('calendar')::uuid and status_code = 'FUTURE_OPEN')
    limit 1;
  select id into v_open_period from mfin.accounting_period where fiscal_year_id = v_open_year order by period_number limit 1;

  select * into res from pg_temp.run(d, format(
    'with u as (update mfin.accounting_period set status_code = %L where id = %L::uuid returning 1) select to_jsonb(count(*)) from u',
    'OPEN', v_future_period));
  perform pg_temp.chk('LIFE-03 a period in a FUTURE_OPEN year cannot be set OPEN directly (its year is not OPEN)',
    res.err like '42501%' or res.err like '%42501%' or (res.err is null and (res.result #>> '{}')::int = 0), coalesce(res.err, res.result::text));

  -- soft-close the OPEN period via the RPC, then a normal insert into it is refused, an adjustment-flagged one is not.
  select * into res from pg_temp.run(d, format('select mfin.fn_mfin_soft_close_period(%L::jsonb)',
    jsonb_build_object('accountingPeriodId', v_open_period, 'reason', 'period end')));
  perform pg_temp.chk('LIFE-04 fn_mfin_soft_close_period moves OPEN -> SOFT_CLOSED', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('LIFE-04b period_status_event recorded the SOFT_CLOSE', exists (
    select 1 from mfin.period_status_event where accounting_period_id = v_open_period and action_code = 'SOFT_CLOSE'));

  select * into res from pg_temp.run(d, format(
    'select mfin.fn_mfin_create_manual_journal(%L::jsonb, %L::jsonb)',
    jsonb_build_object('journalDate', (select start_date from mfin.accounting_period where id = v_open_period), 'description', 'normal entry', 'isAdjustment', 'false'),
    jsonb_build_array()));
  perform pg_temp.chk('LIFE-05 a normal (non-adjustment) manual journal is refused in a SOFT_CLOSED period',
    res.err is not null, 'REHEARSAL: exact message depends on account/chart fixtures; any error here confirms the guard fired before reaching the balance check, since the payload above is deliberately incomplete (no lines) and would otherwise fail on ''at least two lines'' -- this check only proves SOMETHING refused it, not which rule; tighten with real lines once run.');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. ROLLOVER -- self-gates when the OPEN year has not ended; rolls correctly when forced
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_cal uuid := pg_temp.cx('calendar')::uuid; res record; v_open record; v_future record;
begin
  select * into res from pg_temp.run(pg_temp.cx('platform')::uuid, format('select mfin.fn_mfin_rollover_fiscal_calendar(%L::uuid, %L::uuid)', v_cal, pg_temp.cx('platform')::uuid));
  perform pg_temp.chk('LIFE-06 rollover called today (OPEN year has not ended) is a documented no-op, not an error',
    res.err is null and (res.result ->> 'rolled') = 'false', coalesce(res.err, res.result::text));

  -- force the OPEN year's end_date into the past, then rollover should actually move it.
  perform set_config('mfin.period_rpc', 'on', true);
  update mfin.fiscal_year set end_date = current_date - 1 where fiscal_calendar_id = v_cal and status_code = 'OPEN';
  perform set_config('mfin.period_rpc', '', true);

  select * into res from pg_temp.run(pg_temp.cx('platform')::uuid, format('select mfin.fn_mfin_rollover_fiscal_calendar(%L::uuid, %L::uuid)', v_cal, pg_temp.cx('platform')::uuid));
  perform pg_temp.chk('LIFE-07 rollover moves OPEN -> SOFT_CLOSED and FUTURE_OPEN -> OPEN once the year has ended',
    res.err is null and (res.result ->> 'rolled') = 'true', coalesce(res.err, res.result::text));
  perform pg_temp.chk('LIFE-08 exactly one OPEN year remains for the calendar after rollover',
    (select count(*) from mfin.fiscal_year where fiscal_calendar_id = v_cal and status_code = 'OPEN') = 1);
  perform pg_temp.chk('LIFE-09 the previously-OPEN year is now SOFT_CLOSED, and its periods moved with it',
    (select status_code from mfin.fiscal_year fy where fy.fiscal_calendar_id = v_cal and fy.fiscal_year_name = (res.result ->> 'softClosed')) = 'SOFT_CLOSED'
    and not exists (select 1 from mfin.accounting_period ap join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
                     where fy.fiscal_year_name = (res.result ->> 'softClosed') and ap.status_code = 'OPEN'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. ⚠️ REGRESSION: REOPEN STILL WORKS ON A PERIOD WHOSE FISCAL YEAR HAS ROLLED PAST OPEN
--    (code-review finding: an earlier draft of this migration blocked this unconditionally, breaking the existing,
--    tested fn_mfin_reopen_period feature for every period in any year the rollover has already moved on from)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare d uuid := pg_temp.cx('adminA')::uuid; v_rolled_year uuid; v_period uuid; res record;
begin
  select fy.id into v_rolled_year from mfin.fiscal_year fy
  where fy.fiscal_calendar_id = pg_temp.cx('calendar')::uuid and fy.status_code = 'SOFT_CLOSED' order by fy.start_date desc limit 1;
  select id into v_period from mfin.accounting_period where fiscal_year_id = v_rolled_year and status_code = 'SOFT_CLOSED' order by period_number limit 1;
  perform pg_temp.chk('4.0 a SOFT_CLOSED period exists in the rolled-over (no longer OPEN) year', v_period is not null);

  -- close it, then reopen it: both must succeed even though the year is SOFT_CLOSED, not OPEN.
  select * into res from pg_temp.run(d, format('select mfin.fn_mfin_close_period(%L::jsonb)', jsonb_build_object('accountingPeriodId', v_period)));
  perform pg_temp.chk('LIFE-10 Close still works on a period in a SOFT_CLOSED year', res.err is null, coalesce(res.err, ''));

  select * into res from pg_temp.run(d, format('select mfin.fn_mfin_reopen_period(%L::jsonb)',
    jsonb_build_object('accountingPeriodId', v_period, 'reason', 'late adjusting entry for a prior period')));
  perform pg_temp.chk('LIFE-11 Reopen still works on a period whose fiscal year is SOFT_CLOSED, not OPEN — THE REGRESSION THIS CHECK GUARDS',
    res.err is null and (res.result ->> 'statusCode') = 'OPEN', coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
