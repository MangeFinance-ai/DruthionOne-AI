-- 78_ats_rate_visibility_PROPOSED_rollback.sql
-- Inverse of 78: authenticated gets table-level SELECT back on the three tables (the core schema state), the
-- column-level grants 78 made are removed, and both functions are dropped. Idempotent: a re-run is a no-op.
-- Run it before any later migration that depends on fn_can_see_rates / fn_read_rates.
begin;

do $rb$
declare t text;
begin
  foreach t in array array['submission','offer','job_opening'] loop
    if to_regclass('ats.' || t) is null then
      raise exception '78 rollback: ats.% missing. Nothing was changed.', t using errcode = '55000';
    end if;
  end loop;
  foreach t in array array['submission','offer','job_opening'] loop
    -- A table-level REVOKE also drops every column-level SELECT grant on the table; then restore the table grant.
    execute format('revoke select on ats.%I from authenticated', t);
    execute format('grant select on ats.%I to authenticated', t);
  end loop;
end $rb$;

-- vendor_metric_point_read back to the core schema form (same format()/%L route as the core loop, so pg_get_expr
-- equals the original text). Dropped first: the amended policy depends on fn_can_see_rates. Re-runnable.
do $rbp$
begin
  execute 'drop policy if exists vendor_metric_point_read on ats.vendor_metric_point';
  execute format('create policy %I on ats.%I for select to authenticated using ((select ats.fn_can(%L::text[], ''READ'')))',
                 'vendor_metric_point_read', 'vendor_metric_point', array['ATS_VENDOR','ATS_REPORT']);
end $rbp$;

drop function if exists ats.fn_read_rates(text, uuid[]);
drop function if exists ats.fn_can_see_rates();

commit;
