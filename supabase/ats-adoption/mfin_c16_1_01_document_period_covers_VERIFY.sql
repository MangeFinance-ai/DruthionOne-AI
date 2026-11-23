-- Read-only verify for mfin_c16_1_01_document_period_covers_PROPOSED.sql. Selects only.
-- Query 2 is useful BEFORE applying too: it lists the documents that already break the rule.

-- 1. The triggers (expect two, each after its posting-date trigger in name order) and the function's grants (none).
select tgrelid::regclass as on_table, tgname, pg_get_triggerdef(oid) as definition
from pg_trigger where not tgisinternal and tgname like 'trg_mfin_a_\_invoice_posting_%' order by 1, 2;
select p.oid::regprocedure as fn, md5(p.prosrc) as md5, p.prosecdef as security_definer,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute
from pg_proc p where p.oid = to_regprocedure('mfin.fn_mfin_guard_document_period()');

-- 2. Invoices and bills whose period does not cover their posting date, or belongs to another book's calendar (expect none).
select 'AR' as kind, i.organization_id, i.invoice_number as number, i.status_code, i.invoice_date, i.posting_date,
       ap.period_name, ap.start_date, ap.end_date, (fy.fiscal_calendar_id is distinct from ab.fiscal_calendar_id) as other_calendar
from mfin.ar_invoice i join mfin.accounting_book ab on ab.id = i.accounting_book_id
left join mfin.accounting_period ap on ap.id = i.accounting_period_id left join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
where ap.id is null or i.posting_date not between ap.start_date and ap.end_date or fy.fiscal_calendar_id is distinct from ab.fiscal_calendar_id
union all
select 'AP', i.organization_id, i.internal_document_number, i.status_code, i.invoice_date, i.posting_date,
       ap.period_name, ap.start_date, ap.end_date, (fy.fiscal_calendar_id is distinct from ab.fiscal_calendar_id)
from mfin.ap_invoice i join mfin.accounting_book ab on ab.id = i.accounting_book_id
left join mfin.accounting_period ap on ap.id = i.accounting_period_id left join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
where ap.id is null or i.posting_date not between ap.start_date and ap.end_date or fy.fiscal_calendar_id is distinct from ab.fiscal_calendar_id
order by 2, 1, 3;
