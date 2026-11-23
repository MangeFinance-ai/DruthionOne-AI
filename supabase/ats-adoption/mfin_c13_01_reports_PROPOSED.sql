-- Druthion One / MFin — C13: reconciliation report, and DOWNLOAD-gated report export.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c13_01_reports_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c13_01_reports_VERIFY.sql
-- Rolled-back run: supabase/ats-adoption/mfin_c13_01_reports_TEST.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It writes no journal.
--
-- ============================================================================
-- WHAT ALREADY EXISTS (read before writing this file), AND WHAT DOES NOT
-- ============================================================================
-- The six statements the owner listed already have a server-side function, live since
-- 20260930232000_mfin_reporting_and_dashboard: mfin.fn_mfin_run_report(p_report_key, p_query),
-- keys trial-balance / balance-sheet / income-statement / ar-aging / ap-aging / project-margin,
-- each READ-gated on its own interface (MFIN_RPT_TB / _BS / _IS / _AR / _AP / _MARGIN). The
-- frontend already uses it: mfin-ledger.gateway.ts runReport -> ReportScreen.tsx, which renders
--   ReportResult { columns: [{key, label, align?, money?}], rows: [{key, cells, emphasis?, depth?}],
--                  caption?, currency? }
-- So this file does NOT rebuild them (a second copy would be a second truth), and does not
-- touch fn_mfin_run_report.
-- What was missing:
--   1. a reconciliation report;
--   2. export. ReportScreen builds its CSV in the browser from the READ result: nothing on the
--      server checks DOWNLOAD (locked decision L14: export = DOWNLOAD), knows an export
--      happened, or stamps it with L18's header (organization, entity, period, generated-by,
--      generated-at).
--
-- ============================================================================
-- WHAT IT ADDS
-- ============================================================================
--   mfin.fn_mfin_bank_recon_report(p_query jsonb)        READ on MFIN_ACC_BANK_RECON
--       ReportResult of every reconciliation of the active organization, grouped by bank
--       account (an emphasised account row, then its reconciliations at depth 1, newest period
--       first): period, status, statement closing, book balance, difference, prepared by,
--       submitted, approved by, approved, certificate SHA-256, and whether that hash still
--       verifies against the stored snapshot. A DRAFT's book balance and difference are live
--       (fn_mfin_bank_recon_summary); SUBMITTED/APPROVED show what was submitted. Optional
--       query keys: dateFrom / dateTo (or asOf) on period end, bankAccountId, status.
--   mfin.fn_mfin_report_export(p_report_key text, p_query jsonb)
--       The export entry point for all seven reports: the six keys above plus
--       'bank-reconciliations'. Requires READ (through the report itself) AND DOWNLOAD on the
--       report's own interface, returns the same ReportResult plus
--         exportHeader {reportKey, title, organizationId, organizationName, legalEntityId,
--                       legalEntityName, bookCode, asOf, dateFrom, dateTo, caption, currency,
--                       rowCount, generatedBy, generatedByName, generatedAt}
--       and writes one mfin.audit_event REPORT_EXPORTED (key, query, row count).
--
-- FRONTEND (not in this file; noted for the screen work): ReportScreen's Export button should
-- call fn_mfin_report_export and be shown only to DOWNLOAD holders (MfinCan action DOWNLOAD);
-- the gateway's reportArgs would also need to pass bankAccountId / status for the new report.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_missing text; v_src text;
begin
  select string_agg(x.s || '.' || x.f, ', ') into v_missing
  from (values ('mfin', 'fn_mfin_run_report'), ('mfin', 'fn_mfin_read_org'), ('mfin', 'fn_mfin_resolve_book'),
               ('mfin', 'fn_mfin_log_audit_event'), ('mfin', 'fn_mfin_bank_recon_summary'), ('mfin', 'fn_mfin_recon_snapshot_hash'),
               ('admin', 'fn_display_name_for'), ('admin', 'fn_has_interface_privilege_in_org'),
               ('admin', 'fn_session_must_change_password')) as x(s, f)
  where not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = x.s and p.proname = x.f);
  if v_missing is not null then raise exception 'C13 preflight: function(s) not found: %. Nothing was changed.', v_missing; end if;

  -- The export maps the same six keys fn_mfin_run_report maps; refuse if that mapping moved.
  select p.prosrc into v_src from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_run_report';
  select string_agg(k, ', ') into v_missing
  from unnest(array['''trial-balance'' then ''MFIN_RPT_TB''', '''balance-sheet'' then ''MFIN_RPT_BS''', '''income-statement'' then ''MFIN_RPT_IS''',
                    '''ar-aging'' then ''MFIN_RPT_AR''', '''ap-aging'' then ''MFIN_RPT_AP''', '''project-margin'' then ''MFIN_RPT_MARGIN''']) k
  where position(k in v_src) = 0;
  if v_missing is not null then raise exception 'C13 preflight (drift): fn_mfin_run_report no longer maps %. Nothing was changed.', v_missing; end if;

  select string_agg(c, ', ') into v_missing
  from unnest(array['MFIN_RPT_TB', 'MFIN_RPT_BS', 'MFIN_RPT_IS', 'MFIN_RPT_AR', 'MFIN_RPT_AP', 'MFIN_RPT_MARGIN', 'MFIN_ACC_BANK_RECON']) c
  where not exists (select 1 from admin.application_interface ai where ai.interface_code = c and ai.status = true);
  if v_missing is not null then raise exception 'C13 preflight: interface(s) not active: %. Nothing was changed.', v_missing; end if;

  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin'
             and p.proname in ('fn_mfin_bank_recon_report', 'fn_mfin_report_export')) then
    raise exception 'C13 preflight: already applied. Nothing was changed.';
  end if;
  select string_agg(e.t || '.' || e.c, ', ') into v_missing
  from (values ('bank_account', 'account_code'), ('bank_account', 'bank_name'), ('bank_account', 'currency_code'),
               ('bank_reconciliation', 'gl_closing'), ('bank_reconciliation', 'difference'), ('bank_reconciliation', 'snapshot_sha256')) as e(t, c)
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = e.t and ic.column_name = e.c);
  if v_missing is not null then raise exception 'C13 preflight (schema drift): column(s) not found: %. Nothing was changed.', v_missing; end if;

  perform set_config('c13.journal_baseline',
    (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text, true);
end $$;

-- ============================================================================
-- PART 2 — The reconciliation report.
-- ============================================================================
create or replace function mfin.fn_mfin_bank_recon_report(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_q jsonb := coalesce(p_query, '{}'::jsonb);
  v_from date;
  v_to date;
  v_acct uuid;
  v_status text;
  v_rows jsonb;
  v_n int;
  v_ccy text;
  v_cols jsonb;
begin
  -- Authenticated, active app user, active organization, READ on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_BANK_RECON');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  perform mfin.fn_mfin_assert_payload_keys(v_q, array['asOf', 'dateFrom', 'dateTo', 'bookCode', 'periodCode', 'bankAccountId', 'status'],
                                           'The report query');
  v_from := nullif(v_q->>'dateFrom', '')::date;
  v_to := coalesce(nullif(v_q->>'dateTo', ''), nullif(v_q->>'asOf', ''))::date;
  v_acct := nullif(v_q->>'bankAccountId', '')::uuid;
  v_status := upper(nullif(btrim(coalesce(v_q->>'status', '')), ''));
  if v_status is not null and v_status not in ('DRAFT', 'SUBMITTED', 'APPROVED') then
    raise exception 'status must be DRAFT, SUBMITTED or APPROVED.' using errcode = 'invalid_parameter_value';
  end if;

  v_cols := jsonb_build_array(
    jsonb_build_object('key', 'account', 'label', 'Bank account'),
    jsonb_build_object('key', 'period', 'label', 'Period'),
    jsonb_build_object('key', 'status', 'label', 'Status'),
    jsonb_build_object('key', 'statementClosing', 'label', 'Statement closing', 'align', 'right', 'money', true),
    jsonb_build_object('key', 'bookBalance', 'label', 'Book balance', 'align', 'right', 'money', true),
    jsonb_build_object('key', 'difference', 'label', 'Difference', 'align', 'right', 'money', true),
    jsonb_build_object('key', 'preparedBy', 'label', 'Prepared by'),
    jsonb_build_object('key', 'submittedAt', 'label', 'Submitted'),
    jsonb_build_object('key', 'approvedBy', 'label', 'Approved by'),
    jsonb_build_object('key', 'approvedAt', 'label', 'Approved'),
    jsonb_build_object('key', 'certificateSha256', 'label', 'Certificate SHA-256'),
    jsonb_build_object('key', 'certificateVerifies', 'label', 'Hash verifies'));

  with recs as (
    select r.*, ba.account_code, ba.bank_name, ba.currency_code, x.s
    from mfin.bank_reconciliation r
    join mfin.bank_account ba on ba.id = r.bank_account_id
    left join lateral (select mfin.fn_mfin_bank_recon_summary(r.id) as s where r.status = 'DRAFT') x on true
    where r.organization_id = v_org
      and (v_from is null or r.period_end >= v_from) and (v_to is null or r.period_end <= v_to)
      and (v_acct is null or r.bank_account_id = v_acct) and (v_status is null or r.status = v_status)
  ),
  lines as (
    select r.account_code as k1, 0 as k2, null::date as k3, null::uuid as k4,
           jsonb_build_object('key', 'account:' || r.bank_account_id, 'emphasis', true, 'depth', 0,
             'cells', jsonb_build_object('account', concat_ws(' — ', r.account_code, r.bank_name))) as row
    from (select distinct bank_account_id, account_code, bank_name from recs) r
    union all
    select r.account_code, 1, r.period_end, r.id,
           jsonb_build_object('key', r.id::text, 'depth', 1, 'cells', jsonb_build_object(
             'account', r.account_code,
             'period', r.period_start::text || ' to ' || r.period_end::text,
             'status', r.status,
             'statementClosing', r.statement_closing,
             'bookBalance', case when r.status = 'DRAFT' then (r.s->>'glBalance')::numeric else r.gl_closing end,
             'difference', case when r.status = 'DRAFT' then (r.s->>'difference')::numeric else r.difference end,
             'preparedBy', admin.fn_display_name_for(r.prepared_by, r.organization_id),
             'submittedAt', to_char(r.submitted_at at time zone 'UTC', 'YYYY-MM-DD HH24:MI "UTC"'),
             'approvedBy', admin.fn_display_name_for(r.approved_by, r.organization_id),
             'approvedAt', to_char(r.approved_at at time zone 'UTC', 'YYYY-MM-DD HH24:MI "UTC"'),
             'certificateSha256', r.snapshot_sha256,
             'certificateVerifies', case when r.status = 'APPROVED'
                                         then case when mfin.fn_mfin_recon_snapshot_hash(r.snapshot) = r.snapshot_sha256 then 'Yes' else 'NO — snapshot altered' end end))
    from recs r
  )
  select coalesce(jsonb_agg(l.row order by l.k1, l.k2, l.k3 desc nulls first, l.k4), '[]'::jsonb),
         (select count(*) from recs),
         (select case when count(distinct currency_code) = 1 then min(currency_code) end from recs)
    into v_rows, v_n, v_ccy
  from lines l;

  return jsonb_build_object('columns', v_cols, 'rows', v_rows, 'currency', v_ccy,
    'caption', format('Bank reconciliations: %s%s. A draft''s book balance and difference are live; submitted and approved ones are as submitted.',
                      case v_n when 1 then '1 reconciliation' else v_n || ' reconciliations' end,
                      case when v_from is not null or v_to is not null
                           then format(', period end %s to %s', coalesce(v_from::text, 'the start'), coalesce(v_to::text, 'today')) else '' end));
end;
$function$;

-- ============================================================================
-- PART 3 — The export entry point.
-- ============================================================================
create or replace function mfin.fn_mfin_report_export(p_report_key text, p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_key text := lower(btrim(coalesce(p_report_key, '')));
  v_q jsonb := coalesce(p_query, '{}'::jsonb);
  v_code text;
  v_title text;
  v_org bigint;
  v_actor uuid := auth.uid();
  v_now timestamptz := now();
  v_result jsonb;
  v_book uuid;
  v_book_code text;
  v_le uuid;
  v_le_name text;
  v_org_name text;
  v_rows int;
begin
  select m.code, m.title into v_code, v_title
  from (values ('trial-balance', 'MFIN_RPT_TB', 'Trial Balance'), ('balance-sheet', 'MFIN_RPT_BS', 'Balance Sheet'),
               ('income-statement', 'MFIN_RPT_IS', 'Income Statement'), ('ar-aging', 'MFIN_RPT_AR', 'AR Aging'),
               ('ap-aging', 'MFIN_RPT_AP', 'AP Aging'), ('project-margin', 'MFIN_RPT_MARGIN', 'Project Margin'),
               ('bank-reconciliations', 'MFIN_ACC_BANK_RECON', 'Bank Reconciliations')) as m(key, code, title)
  where m.key = v_key;
  if v_code is null then
    raise exception 'Unknown report "%".', p_report_key using errcode = 'invalid_parameter_value';
  end if;
  -- Authenticated, active app user, active organization, READ on the report's interface ...
  v_org := mfin.fn_mfin_read_org(v_code);
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  -- ... and DOWNLOAD on it (L14). FULL_ACCESS never includes DOWNLOAD.
  if not admin.fn_has_interface_privilege_in_org(v_org, array[v_code], 'DOWNLOAD') then
    raise exception 'You do not have permission to export this report in the current organization.' using errcode = '42501';
  end if;

  v_result := case when v_key = 'bank-reconciliations' then mfin.fn_mfin_bank_recon_report(v_q)
                   else mfin.fn_mfin_run_report(v_key, v_q) end;
  v_rows := coalesce(jsonb_array_length(v_result->'rows'), 0);

  v_book := mfin.fn_mfin_resolve_book(v_org, v_q->>'bookCode');
  select to_jsonb(ab) ->> 'book_code', ab.legal_entity_id into v_book_code, v_le from mfin.accounting_book ab where ab.id = v_book;
  select to_jsonb(le) ->> 'legal_name' into v_le_name from mfin.legal_entity le where le.id = v_le;
  select to_jsonb(o) ->> 'organization_name' into v_org_name from admin.organization o where o.organization_id = v_org;

  perform mfin.fn_mfin_log_audit_event('REPORT_EXPORTED', 'report', null,
    jsonb_build_object('reportKey', v_key, 'query', v_q, 'rowCount', v_rows));

  return v_result || jsonb_build_object('exportHeader', jsonb_build_object(
    'reportKey', v_key, 'title', v_title,
    'organizationId', v_org, 'organizationName', v_org_name,
    'legalEntityId', v_le, 'legalEntityName', v_le_name, 'bookCode', v_book_code,
    'asOf', v_q->>'asOf', 'dateFrom', v_q->>'dateFrom', 'dateTo', v_q->>'dateTo',
    'caption', v_result->>'caption', 'currency', v_result->>'currency', 'rowCount', v_rows,
    'generatedBy', v_actor, 'generatedByName', admin.fn_display_name_for(v_actor, v_org), 'generatedAt', v_now));
end;
$function$;

comment on function mfin.fn_mfin_bank_recon_report(jsonb) is
  'C13: every reconciliation of the active organization by bank account, as a ReportResult (READ on MFIN_ACC_BANK_RECON).';
comment on function mfin.fn_mfin_report_export(text, jsonb) is
  'C13: DOWNLOAD-gated export of any MFIN report (the six fn_mfin_run_report keys and bank-reconciliations): the report plus an L18 export header; audited.';

revoke all on function mfin.fn_mfin_bank_recon_report(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_report_export(text, jsonb) from public, anon;
grant execute on function mfin.fn_mfin_bank_recon_report(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_report_export(text, jsonb) to authenticated;

-- ============================================================================
-- PART 4 — Closing assertions (catalog reads only; nothing reads auth.uid()).
-- ============================================================================
do $$
declare v_bad text;
begin
  if (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text
     <> current_setting('c13.journal_baseline') then
    raise exception 'Journal tables changed during C13.';
  end if;
  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname in ('fn_mfin_bank_recon_report', 'fn_mfin_report_export')
    and (not p.prosecdef or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')
         or has_function_privilege('anon', p.oid, 'execute') or not has_function_privilege('authenticated', p.oid, 'execute'));
  if v_bad is not null then raise exception 'Function attributes or execute grants are wrong on: %.', v_bad; end if;
  if (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin'
      and p.proname in ('fn_mfin_bank_recon_report', 'fn_mfin_report_export')) <> 2 then
    raise exception 'Expected the two C13 functions.';
  end if;
  raise notice 'C13 applied: fn_mfin_bank_recon_report and fn_mfin_report_export; fn_mfin_run_report unchanged; no journal touched.';
end $$;

notify pgrst, 'reload schema';

commit;
