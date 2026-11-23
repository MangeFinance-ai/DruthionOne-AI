-- Read-only verify for mfin_c13b_01_export_header_period_PROPOSED.sql. Selects only; runs before or after applying.
-- (fn_mfin_report_export needs an authenticated session, so the header itself is checked by the extended
-- C13 reports TEST, not here.)

-- 1. fn_mfin_report_export: which body is live. Before applying expect state = 'C13' (md5 10bf1a54710fc4e8c9e7f654e8dc9c7d);
--    after, 'C13b'. Anything else is drift, and C13b's preflight refuses it.
select p.oid::regprocedure as signature, md5(p.prosrc) as body_md5,
       case when position('C13b' in p.prosrc) > 0 then 'C13b'
            when md5(p.prosrc) = '10bf1a54710fc4e8c9e7f654e8dc9c7d' then 'C13'
            else 'unknown (drift)' end as state,
       p.prosecdef as security_definer, p.proconfig,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and p.proname = 'fn_mfin_report_export';

-- 2. fn_mfin_run_report still resolves and applies its dates as C13b copies (expect every row true).
select k as expected_line, position(k in p.prosrc) > 0 as present
from pg_proc p join pg_namespace n on n.oid = p.pronamespace,
     unnest(array[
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
where n.nspname = 'mfin' and p.proname = 'fn_mfin_run_report';

-- 3. The period the reports would default to today, per accounting book: the fiscal year containing today
--    (dateFrom default for income-statement / project-margin), or 1 January if none covers today.
select ab.organization_id, to_jsonb(ab) ->> 'book_code' as book_code, ab.status, current_date as as_of_default,
       coalesce(fy.start_date, date_trunc('year', current_date)::date) as date_from_default,
       fy.id is not null as fiscal_year_covers_today
from mfin.accounting_book ab
left join lateral (select f.id, f.start_date from mfin.fiscal_year f
                   where f.fiscal_calendar_id = ab.fiscal_calendar_id and current_date between f.start_date and f.end_date
                   limit 1) fy on true
where ab.organization_id in (180, 221)
order by ab.organization_id, book_code;

-- 4. The REPORT_EXPORTED audit trail, newest first (rows written by real exports; the TEST's are rolled back).
select e.organization_id, e.occurred_at, e.actor, e.detail->>'reportKey' as report_key, e.detail->'query' as query, e.detail->>'rowCount' as row_count
from mfin.audit_event e where e.event_type = 'REPORT_EXPORTED'
order by e.occurred_at desc limit 50;
