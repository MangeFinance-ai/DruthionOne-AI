-- Druthion ATS rate visibility (schema `ats`). PROPOSED -- NOT APPLIED anywhere. Follows 75_ats_commands_fixes_PROPOSED.sql.
-- Owner decision 2026-11-13: pay and bill rates are seen only by organization admins, ATS_ADMIN, Recruiting Manager,
-- Recruiter, Account Manager and platform Admin -- in grant terms, exactly the holders of READ on ATS_SUBMISSION.
-- Not Interviewer, Viewer or Handoff Officer; not candidates (a later candidate portal shows a candidate only the
-- rate of their own submission, through its own scoped function).
--
-- 1. Column privileges. The core schema grants table-level SELECT on every ats table to authenticated, and a
--    column-level REVOKE cannot remove a table-level grant. So, per table, SELECT is revoked at table level and
--    re-granted on every column EXCEPT the protected ones:
--      ats.submission:  bill_rate, pay_rate, payload_snapshot
--      ats.offer:       pay_rate, bill_rate
--      ats.job_opening: bill_rate, pay_rate_max
--    The column list is read from information_schema.columns when this file runs, so it matches the table exactly.
--    CONSEQUENCE: a column added LATER to one of these three tables gets NO select grant for authenticated until a
--    migration grants it explicitly.
--    INSERT and UPDATE privileges are untouched (job_opening keeps its direct-write grants). A PostgREST write that
--    asks for `returning` of a protected column (or `returning *`) now fails with 42501; return only unprotected columns.
--    candidate.expected_rate, rate_unit and currency_code stay readable (not a pay or bill rate).
-- 2. ats.fn_can_see_rates(): the ONE place the rule lives. Change it here to change who sees rates.
-- 3. ats.fn_read_rates(entity, ids): the only way an authenticated caller reads the protected columns. Read-only.
--    Ids that do not exist or belong to another organization are simply absent from the result.
-- Security-definer commands (73-75) are unaffected by the column grants. Several of them return the full submission or
-- offer row (rates included) to the holder of the command's write privilege; under the owner rule above (rates only for
-- holders of READ on ATS_SUBMISSION, decided once in ats.fn_can_see_rates(); candidates see no rates in this phase)
-- every such writer must also hold that READ, which 78_ats_rate_visibility_VERIFY.sql checks.

begin;

-- 0 preflight: fail before acting if a protected column or a dependency is missing --------------------
do $pre$
declare v_missing text;
begin
  select string_agg(p.t || '.' || p.c, ', ') into v_missing
    from (values ('submission','bill_rate'),('submission','pay_rate'),('submission','payload_snapshot'),
                 ('offer','pay_rate'),('offer','bill_rate'),('job_opening','bill_rate'),('job_opening','pay_rate_max')) p(t, c)
   where not exists (select 1 from information_schema.columns c
                      where c.table_schema = 'ats' and c.table_name = p.t and c.column_name = p.c);
  if v_missing is not null then
    raise exception 'ATS78_PRECONDITION: protected column(s) missing: %. Nothing was changed.', v_missing;
  end if;
  if to_regprocedure('ats.fn_can(text[],text)') is null or to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception 'ATS78_PRECONDITION: ats.fn_can or an admin guard helper is missing. Nothing was changed.';
  end if;
end $pre$;

-- 1 column privileges (idempotent: a re-run revokes and re-grants the same set) ------------------------
do $cols$
declare r record; v_cols text;
begin
  for r in select * from (values
      ('submission',  array['bill_rate','pay_rate','payload_snapshot']),
      ('offer',       array['pay_rate','bill_rate']),
      ('job_opening', array['bill_rate','pay_rate_max'])) x(tbl, protected)
  loop
    select string_agg(quote_ident(c.column_name), ', ' order by c.ordinal_position) into v_cols
      from information_schema.columns c
     where c.table_schema = 'ats' and c.table_name = r.tbl and c.column_name <> all (r.protected);
    execute format('revoke select on ats.%I from authenticated', r.tbl);
    -- A column-level grant left by an earlier run on a protected column would survive the table-level revoke.
    execute format('revoke select (%s) on ats.%I from authenticated',
                   (select string_agg(quote_ident(p), ', ') from unnest(r.protected) p), r.tbl);
    execute format('grant select (%s) on ats.%I to authenticated', v_cols, r.tbl);
  end loop;
end $cols$;

-- 2 the rule ------------------------------------------------------------------------------------------
create or replace function ats.fn_can_see_rates()
returns boolean language sql stable set search_path = '' as $$
  select coalesce(ats.fn_can(array['ATS_SUBMISSION'], 'READ'), false)
$$;
alter function ats.fn_can_see_rates() owner to postgres;
revoke all on function ats.fn_can_see_rates() from public, anon;
grant execute on function ats.fn_can_see_rates() to authenticated;

-- 3 the read ------------------------------------------------------------------------------------------
create or replace function ats.fn_read_rates(p_entity text, p_ids uuid[])
returns jsonb language plpgsql stable security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint;
  v_uid uuid;
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then
    raise exception 'No active organization' using errcode = '42501';
  end if;
  v_uid := auth.uid();
  if v_uid is null then
    raise exception 'Not authenticated' using errcode = '42501';
  end if;
  if not ats.fn_can_see_rates() then
    raise exception 'Not authorized to see rates' using errcode = '42501';
  end if;
  if p_entity is null or p_entity not in ('SUBMISSION','OFFER','OPENING') then
    raise exception 'p_entity must be SUBMISSION, OFFER or OPENING' using errcode = '23514';
  end if;
  if p_ids is null or coalesce(cardinality(p_ids), 0) not between 1 and 200 then
    raise exception 'p_ids must hold 1 to 200 ids' using errcode = '23514';
  end if;

  if p_entity = 'SUBMISSION' then
    return coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'bill_rate', s.bill_rate, 'pay_rate', s.pay_rate,
                                                         'payload_snapshot', s.payload_snapshot) order by s.id)
                       from ats.submission s where s.organization_id = v_org and s.id = any (p_ids)), '[]'::jsonb);
  elsif p_entity = 'OFFER' then
    return coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'bill_rate', o.bill_rate, 'pay_rate', o.pay_rate,
                                                         'rate_unit', o.rate_unit, 'currency_code', o.currency_code) order by o.id)
                       from ats.offer o where o.organization_id = v_org and o.id = any (p_ids)), '[]'::jsonb);
  else
    return coalesce((select jsonb_agg(jsonb_build_object('id', j.id, 'bill_rate', j.bill_rate, 'pay_rate_max', j.pay_rate_max,
                                                         'rate_unit', j.rate_unit, 'currency_code', j.currency_code) order by j.id)
                       from ats.job_opening j where j.organization_id = v_org and j.id = any (p_ids)), '[]'::jsonb);
  end if;
end $$;
alter function ats.fn_read_rates(text, uuid[]) owner to postgres;
revoke all on function ats.fn_read_rates(text, uuid[]) from public, anon;
grant execute on function ats.fn_read_rates(text, uuid[]) to authenticated;

-- 4 vendor metric rows: close the derived-rate path ----------------------------------------------------
-- ats.vendor_metric_point is readable by any holder of READ on ATS_VENDOR or ATS_REPORT (core schema policy
-- vendor_metric_point_read). GROSS_BILLING / BILLED_HOURS is an effective bill rate, so a Viewer (ATS_REPORT READ)
-- could derive a rate that fn_read_rates and the column privileges above refuse. Those two metric codes are now
-- visible only when ats.fn_can_see_rates() is true. CASHFLOW and TIMESHEET_COMPLIANCE stay visible to report
-- readers by owner default. The two restrictive policies (active_organization_only, must_change_password_guard)
-- are not touched. Preflight: the policy must be exactly the core original (then it is replaced) or exactly the
-- amended form (a re-run: no-op); anything else is refused with 55000 and the whole transaction rolls back.
-- Both texts are pg_get_expr output captured on a scratch database (core schema; core schema + this block).
do $vmp$
declare
  v_orig constant text := '( SELECT ats.fn_can(''{ATS_VENDOR,ATS_REPORT}''::text[], ''READ''::text) AS fn_can)';
  v_new  constant text := '(( SELECT ats.fn_can(ARRAY[''ATS_VENDOR''::text, ''ATS_REPORT''::text], ''READ''::text) AS fn_can) AND ((metric_code <> ALL (ARRAY[''GROSS_BILLING''::text, ''BILLED_HOURS''::text])) OR ( SELECT ats.fn_can_see_rates() AS fn_can_see_rates)))';
  v_qual text;
  v_why text;
begin
  -- v_why names each wrong attribute (message only; what is accepted is unchanged).
  select pg_get_expr(p.polqual, p.polrelid),
         concat_ws(', ',
           case when p.polcmd <> 'r' then 'command' end,
           case when not p.polpermissive then 'permissive' end,
           case when p.polroles <> array['authenticated'::regrole::oid] then 'roles' end,
           case when p.polwithcheck is not null then 'with_check' end,
           case when pg_get_expr(p.polqual, p.polrelid) is null
                  or pg_get_expr(p.polqual, p.polrelid) not in (v_orig, v_new) then 'text' end)
    into v_qual, v_why
    from pg_catalog.pg_policy p
   where p.polrelid = 'ats.vendor_metric_point'::regclass and p.polname = 'vendor_metric_point_read';
  if not found then v_why := 'missing'; end if;
  if v_why <> '' then
    raise exception 'ATS78_PRECONDITION: policy ats.vendor_metric_point.vendor_metric_point_read not in the expected state (wrong: %; qual: %). Nothing was changed.', v_why, v_qual
      using errcode = '55000';
  end if;
  if v_qual = v_new then
    raise notice 'ATS78: vendor_metric_point_read already amended; no change';
    return;
  end if;
  drop policy vendor_metric_point_read on ats.vendor_metric_point;
  create policy vendor_metric_point_read on ats.vendor_metric_point for select to authenticated
    using ((select ats.fn_can(array['ATS_VENDOR','ATS_REPORT'], 'READ'))
           and (metric_code not in ('GROSS_BILLING','BILLED_HOURS') or (select ats.fn_can_see_rates())));
end $vmp$;

commit;
