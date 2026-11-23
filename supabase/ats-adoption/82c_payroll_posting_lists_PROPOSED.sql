-- File 82c: two READ functions for the Ledger accounts and Post to ledger screens. No table, no data and no existing function is touched.
-- Ledger version 20261119076800 (name payroll_posting_lists). Apply AFTER 82b (20261119076700).
--   mfin.fn_mfin_payroll_legal_entities()          -> {rows: [{id, code, name, currency_code, primary_books, required_roles, mapped_required_roles, mapped_keys, ready}]}
--        READ on MFIN_PAYROLL_SETUP or MFIN_PAYROLL_POSTING (either), the caller's active organization only. 'ready' = exactly one active PRIMARY book and every required role mapped.
--   mfin.fn_mfin_payroll_runs(p_payroll_month date default null) -> {rows: [...]}  READ on MFIN_PAYROLL_POSTING, the caller's active organization only.
--        Approved runs (processing, processed, paid), newest first, each with its posting state (POSTED / EXCLUDED / REVERSED / NOT_POSTED), the latest posting with its journal number,
--        the exclusion reason, and can_post / can_exclude / can_reverse flags that mirror the rules of files 76 (reversal only while the run is 'processing').
-- Why: the existing WFO run list is gated on the WFO application (an MFIN role cannot hold it), and fn_mfin_payroll_integration_errors lists only unposted runs.
-- Both are SECURITY DEFINER with an explicit search_path; granted to authenticated, not anon. They write nothing.
begin;
do $$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261119076800') then raise exception 'PAY82C_DRIFT: file 82c is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119076700') then raise exception 'PAY82C_DRIFT: file 82b is not applied. Apply it first. Nothing was changed.'; end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119076700' and version <> '20261119076800') then raise exception 'PAY82C_DRIFT: a migration newer than 82b is already applied; re-baseline this file first. Nothing was changed.'; end if;
  if to_regprocedure('mfin.fn_mfin_payroll_legal_entities()') is not null or to_regprocedure('mfin.fn_mfin_payroll_runs(date)') is not null then raise exception 'PAY82C_DRIFT: one of the 82c functions already exists. Nothing was changed.'; end if;
  if to_regclass('mfin.payroll_run_posting') is null or to_regclass('mfin.payroll_run_posting_exclusion') is null or to_regclass('mfin.payroll_account_map') is null then raise exception 'PAY82C_DRIFT: files 73 and 76 are not both applied. Nothing was changed.'; end if;
  if (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname = 'fn_mfin_read_org') <> 1
     or (select md5(prosrc) from pg_proc where pronamespace = 'mfin'::regnamespace and proname = 'fn_mfin_read_org') <> 'ab77c039de21deccbfc31caf286c6542' then
    raise exception 'PAY82C_DRIFT: mfin.fn_mfin_read_org has changed since this file was written. Nothing was changed.'; end if;
  if to_regprocedure('mfin.fn_mfin_has_privilege(bigint,text[],text)') is null then raise exception 'PAY82C_DRIFT: mfin.fn_mfin_has_privilege(bigint, text[], text) is missing. Nothing was changed.'; end if;
end $$;

create function mfin.fn_mfin_payroll_legal_entities() returns jsonb
language plpgsql stable security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare v_org bigint; v_required integer;
begin
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not admin.fn_session_account_usable() then raise exception 'No active app user for the current session.' using errcode = '42501'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  -- Either payroll interface may list entities: the Ledger accounts screen (setup) and the Post to ledger screen (posting) both start from it.
  if not mfin.fn_mfin_has_privilege(v_org, array['MFIN_PAYROLL_SETUP', 'MFIN_PAYROLL_POSTING'], 'READ') then
    raise exception 'You do not have permission to view this in the current organization.' using errcode = '42501';
  end if;
  select count(*) into v_required from mfin.payroll_account_role where is_required;
  return jsonb_build_object('rows', coalesce((
    select jsonb_agg(x.j order by x.code) from (
      select le.legal_entity_code as code, jsonb_build_object(
        'id', le.id, 'code', le.legal_entity_code, 'name', le.legal_name, 'currency_code', btrim(le.functional_currency_code),
        'primary_books', b.n, 'required_roles', v_required, 'mapped_required_roles', m.req, 'mapped_keys', m.total,
        'ready', (b.n = 1 and m.req = v_required)) as j
      from mfin.legal_entity le
      cross join lateral (select count(*) as n from mfin.accounting_book ab where ab.legal_entity_id = le.id and ab.book_type = 'PRIMARY' and ab.status = 'ACTIVE') b
      cross join lateral (select count(*) as total, count(distinct pm.role_code) filter (where ro.is_required) as req
                          from mfin.payroll_account_map pm join mfin.payroll_account_role ro on ro.role_code = pm.role_code
                          where pm.legal_entity_id = le.id and pm.status = 'ACTIVE') m
      where le.organization_id = v_org and upper(le.status) = 'ACTIVE') x), '[]'::jsonb));
end
$f$;

create function mfin.fn_mfin_payroll_runs(p_payroll_month date default null) returns jsonb
language plpgsql stable security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare v_org bigint;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_PAYROLL_POSTING');
  return jsonb_build_object('rows', coalesce((
    select jsonb_agg(x.j order by x.payroll_month desc, x.created_at desc, x.run_id) from (
      select r.payroll_month, r.created_at, r.run_id, jsonb_build_object(
        'run_id', r.run_id, 'payroll_month', r.payroll_month, 'period_start', r.period_start, 'period_end', r.period_end, 'run_status', r.status,
        'currency_code', r.currency_code, 'legal_entity_id', r.legal_entity_uuid, 'entity_code', le.legal_entity_code,
        'payslips', s.n, 'gross_pay', s.gross, 'net_pay', s.net,
        'posting_state', st.state,
        'posting', case when pp.id is null then null else jsonb_build_object('id', pp.id, 'status', pp.status, 'journal_entry_id', pp.journal_entry_id, 'journal_number', je.journal_number,
                     'posting_date', pp.posting_date, 'date_reason', pp.date_reason, 'total_debit', pp.total_debit, 'total_credit', pp.total_credit, 'posted_by', pp.posted_by,
                     'posted_at', pp.posted_at, 'reversed_by', pp.reversed_by, 'reversed_at', pp.reversed_at, 'reversal_reason', pp.reversal_reason) end,
        'exclusion', case when ex.run_id is null then null else jsonb_build_object('reason', ex.reason, 'excluded_by', ex.excluded_by, 'excluded_at', ex.excluded_at) end,
        'can_post', (r.legal_entity_uuid is not null and st.state in ('NOT_POSTED', 'REVERSED')),
        'can_exclude', (st.state in ('NOT_POSTED', 'REVERSED')),
        'can_reverse', (st.state = 'POSTED' and r.status = 'processing')) as j
      from wfo.wfo_payroll_run r
      left join mfin.legal_entity le on le.id = r.legal_entity_uuid
      cross join lateral (select count(*) as n, coalesce(sum(p.gross_pay), 0) as gross, coalesce(sum(p.net_pay), 0) as net from wfo.wfo_payslip p where p.run_id = r.run_id) s
      left join mfin.payroll_run_posting_exclusion ex on ex.run_id = r.run_id
      left join lateral (select * from mfin.payroll_run_posting q where q.run_id = r.run_id order by (q.status = 'POSTED') desc, q.posted_at desc limit 1) pp on true
      left join mfin.journal_entry je on je.id = pp.journal_entry_id
      cross join lateral (select case when pp.status = 'POSTED' then 'POSTED' when ex.run_id is not null then 'EXCLUDED' when pp.status = 'REVERSED' then 'REVERSED' else 'NOT_POSTED' end as state) st
      where r.organization_id = v_org and r.status in ('processing', 'processed', 'paid')
        and (p_payroll_month is null or r.payroll_month = date_trunc('month', p_payroll_month)::date)
      order by r.payroll_month desc, r.created_at desc limit 500) x), '[]'::jsonb));
end
$f$;

revoke all on function mfin.fn_mfin_payroll_legal_entities() from public, anon;
revoke all on function mfin.fn_mfin_payroll_runs(date) from public, anon;
grant execute on function mfin.fn_mfin_payroll_legal_entities() to authenticated;
grant execute on function mfin.fn_mfin_payroll_runs(date) to authenticated;

do $$
begin
  if (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname in ('fn_mfin_payroll_legal_entities', 'fn_mfin_payroll_runs')) <> 2 then raise exception 'PAY82C_POSTCHECK: expected both functions.'; end if;
  if has_function_privilege('anon', 'mfin.fn_mfin_payroll_runs(date)', 'execute') or has_function_privilege('anon', 'mfin.fn_mfin_payroll_legal_entities()', 'execute') then raise exception 'PAY82C_POSTCHECK: anon can execute a new function.'; end if;
end $$;

insert into supabase_migrations.schema_migrations (version, name) values ('20261119076800', 'payroll_posting_lists');
notify pgrst, 'reload schema';
commit;
