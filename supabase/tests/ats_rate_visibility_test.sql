-- TEST ONLY — runs after ats_commands_fixes_test.sql (reuses the ats_test helpers) on a scratch DB with
-- 78_ats_rate_visibility_PROPOSED.sql applied. Same convention: one DO block per test, then `select 'PASS: <name>'`.
-- Own users (org 1), each with exactly the grants named:
--   r_sub_reader   aaaaaaaa-0000-0000-0000-0000000000e1  ATS_SUBMISSION READ only (the rate-seeing grant)
--   r_dashboard    aaaaaaaa-0000-0000-0000-0000000000e2  ATS_DASHBOARD READ only   (Viewer shape)
--   r_interview    aaaaaaaa-0000-0000-0000-0000000000e3  ATS_INTERVIEW READ+UPDATE (Interviewer shape)
--   r_offer        aaaaaaaa-0000-0000-0000-0000000000e4  ATS_OFFER READ, ATS_HANDOFF READ+APPROVE (Handoff Officer shape)
-- Own rows: org B application/submission/offer 0000000b-...-00e1/e2/e3. Rates are set on fixture rows of both orgs.

insert into admin.test_membership values
  ('aaaaaaaa-0000-0000-0000-0000000000e1', 1, false), ('aaaaaaaa-0000-0000-0000-0000000000e2', 1, false),
  ('aaaaaaaa-0000-0000-0000-0000000000e3', 1, false), ('aaaaaaaa-0000-0000-0000-0000000000e4', 1, false);
insert into admin.test_interface_grant values
  ('aaaaaaaa-0000-0000-0000-0000000000e1', 1, 'ATS_SUBMISSION', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000e2', 1, 'ATS_DASHBOARD', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000e3', 1, 'ATS_INTERVIEW', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000e3', 1, 'ATS_INTERVIEW', 'UPDATE'),
  ('aaaaaaaa-0000-0000-0000-0000000000e4', 1, 'ATS_OFFER', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000e4', 1, 'ATS_HANDOFF', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000e4', 1, 'ATS_HANDOFF', 'APPROVE');
insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage)
values ('0000000b-0000-0000-0000-0000000000e1', 2, '0000000b-0000-0000-0000-000000000021', '0000000b-0000-0000-0000-000000000010', 'OFFER');
insert into ats.submission (id, organization_id, application_id, status, bill_rate, pay_rate, payload_snapshot)
values ('0000000b-0000-0000-0000-0000000000e2', 2, '0000000b-0000-0000-0000-0000000000e1', 'DRAFT', 222, 111, '{"bill_rate": 222}');
insert into ats.offer (id, organization_id, application_id, version_no, status, pay_rate, bill_rate)
values ('0000000b-0000-0000-0000-0000000000e3', 2, '0000000b-0000-0000-0000-0000000000e1', 1, 'DRAFT', 111, 222);
update ats.submission set bill_rate = 90, pay_rate = 60, payload_snapshot = '{"bill_rate": 90}' where id = '0000000a-0000-0000-0000-000000000070';
update ats.offer set pay_rate = 61, bill_rate = 91 where id = '0000000a-0000-0000-0000-000000000050';
update ats.job_opening set bill_rate = 92, pay_rate_max = 62 where id = '0000000a-0000-0000-0000-000000000010';
update ats.job_opening set bill_rate = 222, pay_rate_max = 111 where id = '0000000b-0000-0000-0000-000000000010';

-- @test read_rates_allowed_own_org
-- ATS_SUBMISSION READ alone is enough, for all three entities (the rule is one predicate, not per entity).
do $$
declare r jsonb;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-0000000000e1');
  if not ats.fn_can_see_rates() then raise exception 'fn_can_see_rates false for ATS_SUBMISSION READ'; end if;
  r := ats.fn_read_rates('SUBMISSION', array['0000000a-0000-0000-0000-000000000070'::uuid]);
  if r <> '[{"id": "0000000a-0000-0000-0000-000000000070", "bill_rate": 90.00, "pay_rate": 60.00, "payload_snapshot": {"bill_rate": 90}}]'::jsonb then
    raise exception 'SUBMISSION gave %', r; end if;
  r := ats.fn_read_rates('OFFER', array['0000000a-0000-0000-0000-000000000050'::uuid]);
  if r <> '[{"id": "0000000a-0000-0000-0000-000000000050", "bill_rate": 91.00, "pay_rate": 61.00, "rate_unit": "HOUR", "currency_code": "USD"}]'::jsonb then
    raise exception 'OFFER gave %', r; end if;
  r := ats.fn_read_rates('OPENING', array['0000000a-0000-0000-0000-000000000010'::uuid]);
  if r <> '[{"id": "0000000a-0000-0000-0000-000000000010", "bill_rate": 92.00, "pay_rate_max": 62.00, "rate_unit": "HOUR", "currency_code": "USD"}]'::jsonb then
    raise exception 'OPENING gave %', r; end if;
  perform ats_test.t_admin();
end $$;
select 'PASS: read_rates_allowed_own_org';

-- @test read_rates_refused_without_submission_read_42501
-- Viewer, Interviewer and Handoff Officer shapes, plus a member with no ATS grants.
do $$
declare u uuid; e text;
begin
  foreach u in array array['aaaaaaaa-0000-0000-0000-0000000000e2','aaaaaaaa-0000-0000-0000-0000000000e3',
                           'aaaaaaaa-0000-0000-0000-0000000000e4','aaaaaaaa-0000-0000-0000-000000000002']::uuid[] loop
    perform ats_test.t_as(u);
    if ats.fn_can_see_rates() then raise exception '% can see rates', u; end if;
    foreach e in array array['SUBMISSION','OFFER','OPENING'] loop
      perform ats_test.t_expect(format('select ats.fn_read_rates(%L, array[%L::uuid])', e, '0000000a-0000-0000-0000-000000000070'), '42501');
    end loop;
    perform ats_test.t_admin();
  end loop;
end $$;
select 'PASS: read_rates_refused_without_submission_read_42501';

-- @test read_rates_cross_tenant_absent
do $$
declare r jsonb;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats.fn_read_rates('SUBMISSION', array['0000000b-0000-0000-0000-0000000000e2', '0000000a-0000-0000-0000-000000000070',
                                             '0000000a-0000-0000-0000-0000000000ff']::uuid[]);
  if jsonb_array_length(r) <> 1 or r->0->>'id' <> '0000000a-0000-0000-0000-000000000070' then raise exception 'SUBMISSION gave %', r; end if;
  if ats.fn_read_rates('OFFER', array['0000000b-0000-0000-0000-0000000000e3'::uuid]) <> '[]' then raise exception 'org B offer leaked'; end if;
  if ats.fn_read_rates('OPENING', array['0000000b-0000-0000-0000-000000000010'::uuid]) <> '[]' then raise exception 'org B opening leaked'; end if;
  perform ats_test.t_admin();
end $$;
select 'PASS: read_rates_cross_tenant_absent';

-- @test read_rates_must_change_password_42501
do $$
declare e text;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000003');
  e := ats_test.t_err(format('select ats.fn_read_rates(%L, array[%L::uuid])', 'SUBMISSION', '0000000a-0000-0000-0000-000000000070'));
  perform ats_test.t_admin();
  if e <> '42501|must_change_password' then raise exception 'got %', e; end if;
end $$;
select 'PASS: read_rates_must_change_password_42501';

-- @test protected_columns_unreadable_others_readable
do $$
declare q text; n int;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  foreach q in array array['select pay_rate from ats.submission', 'select bill_rate from ats.submission',
                           'select payload_snapshot from ats.submission', 'select * from ats.submission',
                           'select pay_rate from ats.offer', 'select bill_rate from ats.offer', 'select * from ats.offer',
                           'select bill_rate from ats.job_opening', 'select pay_rate_max from ats.job_opening',
                           'select * from ats.job_opening',
                           'select id from ats.submission where pay_rate > 0', 'select id from ats.offer order by bill_rate'] loop
    perform ats_test.t_expect(q, '42501');
  end loop;
  -- unprotected columns still work, and RLS still filters by organization
  select count(*) into n from (select id, status from ats.submission) s;
  if n < 1 then raise exception 'org A submissions invisible'; end if;
  if exists (select 1 from ats.submission where organization_id <> 1) or exists (select 1 from ats.offer where organization_id <> 1)
     or exists (select 1 from ats.job_opening where organization_id <> 1) then raise exception 'RLS leak'; end if;
  perform id, status, rate_unit, currency_code from ats.offer;
  perform id, title, rate_unit, currency_code from ats.job_opening;
  perform ats_test.t_admin();
  if (select count(*) from ats.submission where organization_id = 2) < 1 then raise exception 'org B row missing: RLS check is vacuous'; end if;
end $$;
select 'PASS: protected_columns_unreadable_others_readable';

-- @test opening_writer_direct_insert_update_still_work
-- INSERT/UPDATE privileges unchanged. `returning *` (what PostgREST asks for with Prefer: return=representation)
-- now fails with 42501 because it reads the protected columns; returning only unprotected columns works.
do $$
declare v_id uuid := '0000000a-0000-0000-0000-0000000000e5'; e text;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  insert into ats.job_opening (id, organization_id, title, client_name, bill_rate, pay_rate_max)
  values (v_id, 1, 'Rate Writer', 'Client A', 100, 70);
  update ats.job_opening set bill_rate = 101, pay_rate_max = 71 where id = v_id;
  e := ats_test.t_err($q$insert into ats.job_opening (organization_id, title, client_name, bill_rate) values (1, 'R*', 'Client A', 5) returning *$q$);
  raise notice 'insert ... returning * -> %', e;
  if split_part(e, '|', 1) <> '42501' then raise exception 'returning * gave %', e; end if;
  e := ats_test.t_err($q$update ats.job_opening set bill_rate = 102 where id = '0000000a-0000-0000-0000-0000000000e5' returning bill_rate$q$);
  if split_part(e, '|', 1) <> '42501' then raise exception 'update returning bill_rate gave %', e; end if;
  perform ats_test.t_run($q$with x as (insert into ats.job_opening (organization_id, title, client_name, bill_rate) values (1, 'R id', 'Client A', 5) returning id) select to_jsonb(x) from x$q$);
  perform ats_test.t_admin();
  if (select (bill_rate, pay_rate_max) from ats.job_opening where id = v_id) is distinct from (101.00::numeric, 71.00::numeric) then
    raise exception 'write did not land';
  end if;
end $$;
select 'PASS: opening_writer_direct_insert_update_still_work';

-- @test read_rates_validation_23514
do $$
declare q text;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  foreach q in array array[
    $q$select ats.fn_read_rates('CANDIDATE', array['0000000a-0000-0000-0000-000000000070'::uuid])$q$,
    $q$select ats.fn_read_rates(null, array['0000000a-0000-0000-0000-000000000070'::uuid])$q$,
    $q$select ats.fn_read_rates('SUBMISSION', null)$q$,
    $q$select ats.fn_read_rates('SUBMISSION', '{}'::uuid[])$q$,
    $q$select ats.fn_read_rates('SUBMISSION', array(select gen_random_uuid() from generate_series(1, 201)))$q$] loop
    perform ats_test.t_expect(q, '23514');
  end loop;
  perform ats.fn_read_rates('SUBMISSION', array(select gen_random_uuid() from generate_series(1, 200)));  -- 200 is allowed
  perform ats_test.t_admin();
end $$;
select 'PASS: read_rates_validation_23514';

-- @test anon_and_public_cannot_execute
-- PUBLIC is checked through a role with no grants of its own (it can only inherit PUBLIC's EXECUTE).
do $$
declare s text;
begin
  if not exists (select 1 from pg_roles where rolname = 'ats_test_nobody') then create role ats_test_nobody nologin; end if;
  foreach s in array array['ats.fn_can_see_rates()', 'ats.fn_read_rates(text,uuid[])'] loop
    if has_function_privilege('anon', s, 'EXECUTE') then raise exception 'anon executes %', s; end if;
    if has_function_privilege('ats_test_nobody', s, 'EXECUTE') then raise exception 'PUBLIC (role with no grants) executes %', s; end if;
    if not has_function_privilege('authenticated', s, 'EXECUTE') then raise exception 'authenticated cannot execute %', s; end if;
  end loop;
end $$;
select 'PASS: anon_and_public_cannot_execute';

-- vendor_metric_point derived-rate path (78 block 4). GROSS_BILLING / BILLED_HOURS = an effective bill rate.
-- Own users (org 1), each with exactly the grants named (the stub's fn_has_interface_privilege_in_org is a stand-in
-- for the platform's grant resolution, not the real one):
--   m_viewer     aaaaaaaa-0000-0000-0000-0000000000f1  ATS_REPORT READ + ATS_DASHBOARD READ           (Viewer shape)
--   m_recruiter  aaaaaaaa-0000-0000-0000-0000000000f2  ATS_VENDOR READ + ATS_REPORT READ + ATS_SUBMISSION READ (Recruiter shape)
--   m_vendor     aaaaaaaa-0000-0000-0000-0000000000f3  ATS_VENDOR READ only
-- Metric rows: all four codes for org A vendor and for org B vendor.
insert into admin.test_membership values
  ('aaaaaaaa-0000-0000-0000-0000000000f1', 1, false), ('aaaaaaaa-0000-0000-0000-0000000000f2', 1, false),
  ('aaaaaaaa-0000-0000-0000-0000000000f3', 1, false);
insert into admin.test_interface_grant values
  ('aaaaaaaa-0000-0000-0000-0000000000f1', 1, 'ATS_REPORT', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000f1', 1, 'ATS_DASHBOARD', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000f2', 1, 'ATS_VENDOR', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000f2', 1, 'ATS_REPORT', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000f2', 1, 'ATS_SUBMISSION', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000f3', 1, 'ATS_VENDOR', 'READ');
insert into ats.vendor_metric_point (organization_id, vendor_id, metric_code, period_start, period_end, numeric_value, source_revision)
select v.org, v.vendor, m, date '2026-10-01', date '2026-10-31', 100, 'test'
  from (values (1::bigint, '0000000a-0000-0000-0000-000000000001'::uuid), (2, '0000000b-0000-0000-0000-000000000001')) v(org, vendor)
 cross join unnest(array['BILLED_HOURS','GROSS_BILLING','CASHFLOW','TIMESHEET_COMPLIANCE']) m;

-- @test metric_viewer_sees_no_billing_codes
do $$
declare v text;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-0000000000f1');
  select string_agg(distinct metric_code, ',' order by metric_code) into v from ats.vendor_metric_point;
  perform ats_test.t_admin();
  if v is distinct from 'CASHFLOW,TIMESHEET_COMPLIANCE' then raise exception 'viewer sees %', v; end if;
end $$;
select 'PASS: metric_viewer_sees_no_billing_codes';

-- @test metric_recruiter_sees_all_four_codes
do $$
declare v text;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-0000000000f2');
  select string_agg(distinct metric_code, ',' order by metric_code) into v from ats.vendor_metric_point;
  perform ats_test.t_admin();
  if v is distinct from 'BILLED_HOURS,CASHFLOW,GROSS_BILLING,TIMESHEET_COMPLIANCE' then raise exception 'recruiter sees %', v; end if;
end $$;
select 'PASS: metric_recruiter_sees_all_four_codes';

-- @test metric_vendor_read_only_sees_no_billing_codes
do $$
declare v text;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-0000000000f3');
  select string_agg(distinct metric_code, ',' order by metric_code) into v from ats.vendor_metric_point;
  perform ats_test.t_admin();
  if v is distinct from 'CASHFLOW,TIMESHEET_COMPLIANCE' then raise exception 'ATS_VENDOR READ only sees %', v; end if;
end $$;
select 'PASS: metric_vendor_read_only_sees_no_billing_codes';

-- @test metric_cross_tenant_absent
do $$
declare n int; o int;
begin
  if (select count(*) from ats.vendor_metric_point where organization_id = 2) <> 4 then raise exception 'org B rows missing: check is vacuous'; end if;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  select count(*), count(*) filter (where organization_id <> 1) into n, o from ats.vendor_metric_point;
  perform ats_test.t_admin();
  if o <> 0 or n <> 4 then raise exception 'org A recruiter sees % rows, % from another org', n, o; end if;
end $$;
select 'PASS: metric_cross_tenant_absent';

-- @test metric_must_change_password_sees_nothing
do $$
declare n int;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000003');
  select count(*) into n from ats.vendor_metric_point;
  perform ats_test.t_admin();
  if n <> 0 then raise exception 'must-change-password user sees % rows', n; end if;
end $$;
select 'PASS: metric_must_change_password_sees_nothing';
