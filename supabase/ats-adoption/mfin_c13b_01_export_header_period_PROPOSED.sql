-- Druthion One / MFin — C13b: the export header carries the period each report actually used.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c13b_01_export_header_period_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c13b_01_export_header_period_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c13_01_reports_TEST.sql (extended for C13b; run it after applying this file)
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It writes no journal.
--
-- ============================================================================
-- THE DEFECT
-- ============================================================================
-- C13's mfin.fn_mfin_report_export copies asOf / dateFrom / dateTo into exportHeader straight from the
-- caller's query. The screen normally sends none, so all three come back null, while the caption shows
-- the dates fn_mfin_run_report actually used (its defaults: today, and the start of the fiscal year).
-- Locked decision L18 requires the period in the export header.
--
-- ============================================================================
-- THE FIX
-- ============================================================================
-- Only fn_mfin_report_export is replaced. Its body is C13's (md5 10bf1a54710fc4e8c9e7f654e8dc9c7d,
-- checked in PART 1) with one change: the three header fields are now the dates the report used.
--   Point-in-time reports, trial-balance / balance-sheet / ar-aging / ap-aging:
--       asOf = coalesce(asOf, dateTo, today);                      dateFrom = dateTo = null.
--   Period reports, income-statement / project-margin:
--       dateTo   = coalesce(dateTo, asOf, today);
--       dateFrom = coalesce(dateFrom, start of the fiscal year containing dateTo, 1 January of that year);
--       asOf = null.
--   bank-reconciliations (C13's own report) has no defaults: it filters period_end by dateFrom and by
--       dateTo (or asOf), and an absent bound means "no bound". The header carries exactly those filters,
--       so a null there means unbounded, not unknown.
--   If the organization has no accounting book, fn_mfin_run_report returns an empty result with no
--   period; the header's dates stay null for that case only.
-- Values are ISO dates ("2026-10-23"), where C13 echoed whatever text the caller sent.
--
-- ⚠️ ONE SOURCE OF TRUTH, CHECKED. The dates are resolved with the exact expressions fn_mfin_run_report
-- (20260930232000) uses. fn_mfin_run_report is not changed, because a second report path would be a
-- second truth. PART 1 refuses unless those expressions, and the lines that apply them to each report,
-- are still in the live body. If someone changes the report's defaults, this file refuses instead of
-- quietly diverging. The extended C13 TEST also compares every header date with the report's own caption.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_src text; v_missing text; v_md5 text;
begin
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_report_export';
  if v_md5 is null then raise exception 'C13b preflight: mfin.fn_mfin_report_export not found; C13 must be live. Nothing was changed.'; end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'mfin' and p.proname = 'fn_mfin_report_export' and position('C13b' in p.prosrc) > 0) then
    raise exception 'C13b preflight: already applied. Nothing was changed.';
  end if;
  if v_md5 <> '10bf1a54710fc4e8c9e7f654e8dc9c7d' then
    raise exception 'C13b preflight (drift): fn_mfin_report_export is not C13''s body (md5 %, expected 10bf1a54710fc4e8c9e7f654e8dc9c7d). Nothing was changed.', v_md5;
  end if;

  select string_agg(x.s || '.' || x.f, ', ') into v_missing
  from (values ('mfin', 'fn_mfin_run_report'), ('mfin', 'fn_mfin_bank_recon_report'), ('mfin', 'fn_mfin_query_date'),
               ('mfin', 'fn_mfin_read_org'), ('mfin', 'fn_mfin_resolve_book'), ('mfin', 'fn_mfin_log_audit_event'),
               ('admin', 'fn_display_name_for'), ('admin', 'fn_has_interface_privilege_in_org'),
               ('admin', 'fn_session_must_change_password'), ('admin', 'fn_caller_organization_id')) as x(s, f)
  where not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = x.s and p.proname = x.f);
  if v_missing is not null then raise exception 'C13b preflight: function(s) not found: %. Nothing was changed.', v_missing; end if;

  -- fn_mfin_run_report still resolves and applies its dates exactly as this file copies.
  select p.prosrc into v_src from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_run_report';
  select string_agg(k, ' | ') into v_missing
  from unnest(array[
    'v_as_of := coalesce(mfin.fn_mfin_query_date(v_q, ''asOf''), mfin.fn_mfin_query_date(v_q, ''dateTo''), current_date);',
    'v_to    := coalesce(mfin.fn_mfin_query_date(v_q, ''dateTo''), mfin.fn_mfin_query_date(v_q, ''asOf''), current_date);',
    'from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id',
    'where ab.id = v_book and v_to between fy.start_date and fy.end_date limit 1;',
    'v_from  := coalesce(mfin.fn_mfin_query_date(v_q, ''dateFrom''), v_fy_start, date_trunc(''year'', v_to)::date);',
    'v_book := mfin.fn_mfin_resolve_book(v_org, v_q->>''bookCode'');',
    'from mfin.fn_mfin_gl_lines(v_book, null, v_as_of) g',
    'from mfin.fn_mfin_gl_lines(v_book, v_from, v_to) g',
    'i.invoice_date <= v_as_of',
    'Trial balance as of %s', 'Balance sheet as of %s', 'Income statement %s – %s', 'ageing as of %s', 'Project margin %s – %s']) k
  where position(k in v_src) = 0;
  if v_missing is not null then
    raise exception 'C13b preflight (drift): fn_mfin_run_report no longer contains: %. Its date handling changed; this file would disagree with it. Nothing was changed.', v_missing;
  end if;

  select string_agg(e.t || '.' || e.c, ', ') into v_missing
  from (values ('accounting_book', 'id'), ('accounting_book', 'fiscal_calendar_id'), ('accounting_book', 'legal_entity_id'),
               ('fiscal_year', 'fiscal_calendar_id'), ('fiscal_year', 'start_date'), ('fiscal_year', 'end_date')) as e(t, c)
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = e.t and ic.column_name = e.c);
  if v_missing is not null then raise exception 'C13b preflight (schema drift): column(s) not found: mfin.%. Nothing was changed.', v_missing; end if;
end $$;

-- ============================================================================
-- PART 2 — fn_mfin_report_export, C13's body plus the period it reports.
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
  v_as_of date;
  v_from date;
  v_to date;
  v_fy_start date;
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

  -- C13b (L18): the period the report used, resolved with fn_mfin_run_report's own expressions
  -- (PART 1 of mfin_c13b_01 checks they are still there).
  if v_key = 'bank-reconciliations' then
    -- fn_mfin_bank_recon_report's filters on period_end; null = no bound.
    v_from := nullif(v_q->>'dateFrom', '')::date;
    v_to := coalesce(nullif(v_q->>'dateTo', ''), nullif(v_q->>'asOf', ''))::date;
  elsif v_book is not null then
    v_as_of := coalesce(mfin.fn_mfin_query_date(v_q, 'asOf'), mfin.fn_mfin_query_date(v_q, 'dateTo'), current_date);
    v_to    := coalesce(mfin.fn_mfin_query_date(v_q, 'dateTo'), mfin.fn_mfin_query_date(v_q, 'asOf'), current_date);
    select fy.start_date into v_fy_start
    from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
    where ab.id = v_book and v_to between fy.start_date and fy.end_date limit 1;
    v_from  := coalesce(mfin.fn_mfin_query_date(v_q, 'dateFrom'), v_fy_start, date_trunc('year', v_to)::date);
    if v_key in ('trial-balance', 'balance-sheet', 'ar-aging', 'ap-aging') then
      v_from := null; v_to := null;    -- point in time
    else
      v_as_of := null;                 -- income-statement, project-margin: a period
    end if;
  end if;

  perform mfin.fn_mfin_log_audit_event('REPORT_EXPORTED', 'report', null,
    jsonb_build_object('reportKey', v_key, 'query', v_q, 'rowCount', v_rows));

  return v_result || jsonb_build_object('exportHeader', jsonb_build_object(
    'reportKey', v_key, 'title', v_title,
    'organizationId', v_org, 'organizationName', v_org_name,
    'legalEntityId', v_le, 'legalEntityName', v_le_name, 'bookCode', v_book_code,
    'asOf', v_as_of, 'dateFrom', v_from, 'dateTo', v_to,
    'caption', v_result->>'caption', 'currency', v_result->>'currency', 'rowCount', v_rows,
    'generatedBy', v_actor, 'generatedByName', admin.fn_display_name_for(v_actor, v_org), 'generatedAt', v_now));
end;
$function$;

comment on function mfin.fn_mfin_report_export(text, jsonb) is
  'C13/C13b: DOWNLOAD-gated export of any MFIN report (the six fn_mfin_run_report keys and bank-reconciliations): the report plus an L18 export header whose asOf / dateFrom / dateTo are the dates the report used; audited.';

-- create or replace keeps the existing grants; restate them so this file stands alone.
revoke all on function mfin.fn_mfin_report_export(text, jsonb) from public, anon;
grant execute on function mfin.fn_mfin_report_export(text, jsonb) to authenticated;

-- ============================================================================
-- PART 3 — Closing assertions (catalog reads only; nothing reads auth.uid()).
-- ============================================================================
do $$
begin
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                 where n.nspname = 'mfin' and p.proname = 'fn_mfin_report_export'
                   and p.prosecdef and position('C13b' in p.prosrc) > 0
                   and exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')
                   and has_function_privilege('authenticated', p.oid, 'execute')
                   and not has_function_privilege('anon', p.oid, 'execute')) then
    raise exception 'fn_mfin_report_export is not the C13b body, or its attributes / grants are wrong.';
  end if;
  if (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_report_export') <> 1 then
    raise exception 'Expected exactly one fn_mfin_report_export.';
  end if;
  raise notice 'C13b applied: fn_mfin_report_export now puts the period each report used in exportHeader (asOf / dateFrom / dateTo); fn_mfin_run_report unchanged.';
end $$;

notify pgrst, 'reload schema';

commit;
