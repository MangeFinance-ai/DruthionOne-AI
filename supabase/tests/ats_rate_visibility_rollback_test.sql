-- TEST ONLY — runs after rollbacks/78_ats_rate_visibility_PROPOSED_rollback.sql (78 is rolled back first, before any
-- earlier ATS rollback). Same convention: one DO block per test, then `select 'PASS: <name>'`.

-- @test rollback_78_restores_table_select_and_drops_functions
do $$
declare t text;
begin
  foreach t in array array['submission','offer','job_opening'] loop
    if not has_table_privilege('authenticated', 'ats.' || t, 'SELECT') then raise exception 'no table-level SELECT on ats.%', t; end if;
    -- table-level ACL only: no leftover column-level grants
    if exists (select 1 from pg_catalog.pg_attribute a where a.attrelid = ('ats.' || t)::regclass and a.attacl is not null) then
      raise exception 'column-level ACL left on ats.%', t;
    end if;
  end loop;
  if to_regprocedure('ats.fn_can_see_rates()') is not null or to_regprocedure('ats.fn_read_rates(text,uuid[])') is not null then
    raise exception '78 functions still exist';
  end if;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform pay_rate, payload_snapshot from ats.submission;
  perform pay_rate from ats.offer;
  perform bill_rate, pay_rate_max from ats.job_opening;
  perform ats_test.t_admin();
end $$;
select 'PASS: rollback_78_restores_table_select_and_drops_functions';

-- @test rollback_78_restores_vendor_metric_point_read
do $$
declare v text;
begin
  if (select pg_get_expr(p.polqual, p.polrelid) from pg_catalog.pg_policy p
       where p.polrelid = 'ats.vendor_metric_point'::regclass and p.polname = 'vendor_metric_point_read')
     is distinct from '( SELECT ats.fn_can(''{ATS_VENDOR,ATS_REPORT}''::text[], ''READ''::text) AS fn_can)' then
    raise exception 'vendor_metric_point_read is not the core original';
  end if;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-0000000000f1');
  select string_agg(distinct metric_code, ',' order by metric_code) into v from ats.vendor_metric_point;
  perform ats_test.t_admin();
  if v is distinct from 'BILLED_HOURS,CASHFLOW,GROSS_BILLING,TIMESHEET_COMPLIANCE' then raise exception 'viewer after rollback sees %', v; end if;
end $$;
select 'PASS: rollback_78_restores_vendor_metric_point_read';
