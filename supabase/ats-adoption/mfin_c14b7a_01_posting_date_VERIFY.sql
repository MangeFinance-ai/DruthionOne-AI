-- Read-only verify for mfin_c14b7a_01_posting_date_PROPOSED.sql. Selects only.
-- Query 0 runs before applying (expect the three pinned md5s); 1-4 after.

-- 0. The three live bodies C14b-7a rebuilds (before: 2a8bad7f… / 78bdc1cf… / a85654a7…; after: e6333542… / 8977a41a… / c06d4622…).
select p.oid::regprocedure as fn, md5(p.prosrc) as md5, position(E'\r' in p.prosrc) > 0 as has_cr
from pg_proc p where p.oid in ('mfin.fn_mfin_post_document(text,uuid)'::regprocedure, 'mfin.fn_mfin_close_period(jsonb)'::regprocedure,
                               'mfin.fn_mfin_run_report(text,jsonb)'::regprocedure);

-- ── After applying ─────────────────────────────────────────────────────────

-- 1. Documents whose posting date differs from their invoice date (right after applying: none).
select 'AR' as kind, organization_id, invoice_number as number, invoice_date, posting_date, due_date from mfin.ar_invoice where posting_date <> invoice_date
union all
select 'AP', organization_id, internal_document_number, invoice_date, posting_date, due_date from mfin.ap_invoice where posting_date <> invoice_date
order by 2, 1, 3;

-- 2. Every posted invoice / bill whose journal date is not its posting date (expect none).
select 'AR' as kind, i.invoice_number as number, i.posting_date, je.journal_date from mfin.ar_invoice i join mfin.journal_entry je on je.id = i.posted_journal_entry_id where je.journal_date <> i.posting_date
union all
select 'AP', i.internal_document_number, i.posting_date, je.journal_date from mfin.ap_invoice i join mfin.journal_entry je on je.id = i.posted_journal_entry_id where je.journal_date <> i.posting_date;

-- 3. The triggers and checks.
select tgrelid::regclass as on_table, tgname from pg_trigger where not tgisinternal and tgname like 'trg_mfin_a_\_invoice_posting_date' order by 1;
select conrelid::regclass as on_table, conname, pg_get_constraintdef(oid) from pg_constraint where conname like 'chk_mfin_a_\_invoice_posting_date';

-- 4. Functions that still name invoice_date (C14b-7b and -7c change the void / credit-note / import ones; the rest use it as
--    the document date, e.g. lists and the header guard).
select p.oid::regprocedure from pg_proc p where p.pronamespace = 'mfin'::regnamespace and p.prosrc ~ '\yinvoice_date\y' order by 1;
