-- Rollback for mfin_c13b_01_export_header_period_PROPOSED.sql
--
-- Puts back C13's fn_mfin_report_export exactly: the function below is copied byte-for-byte from
-- mfin_c13_01_reports_PROPOSED.sql, and the closing check requires its md5 to be C13's again
-- (10bf1a54710fc4e8c9e7f654e8dc9c7d). The export header then echoes the caller's asOf / dateFrom / dateTo
-- again (null when the screen sends none). Nothing else changes; no data is touched.
begin;

do $$
begin
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                 where n.nspname = 'mfin' and p.proname = 'fn_mfin_report_export' and position('C13b' in p.prosrc) > 0) then
    raise exception 'C13b rollback refused: fn_mfin_report_export is not the C13b body. Nothing was changed.';
  end if;
end $$;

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

comment on function mfin.fn_mfin_report_export(text, jsonb) is
  'C13: DOWNLOAD-gated export of any MFIN report (the six fn_mfin_run_report keys and bank-reconciliations): the report plus an L18 export header; audited.';

revoke all on function mfin.fn_mfin_report_export(text, jsonb) from public, anon;
grant execute on function mfin.fn_mfin_report_export(text, jsonb) to authenticated;

do $$
begin
  if (select md5(p.prosrc) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'mfin' and p.proname = 'fn_mfin_report_export') is distinct from '10bf1a54710fc4e8c9e7f654e8dc9c7d' then
    raise exception 'Rollback incomplete: fn_mfin_report_export is not C13''s body.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
