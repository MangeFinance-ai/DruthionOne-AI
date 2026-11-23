-- Read-only verify for mfin_c14b7c_01_import_true_dates_PROPOSED.sql. Selects only.

-- 0. The four bodies (before: d22a3751… / d8bec028… / 343a0035… / d3642ebf…;
--    after: ff6b3fac… / 31a9010e… / 65ee875b… / 73283109…). Run BEFORE applying: all four must show "before".
select p.oid::regprocedure as fn, md5(p.prosrc) as md5, position(E'\r' in p.prosrc) > 0 as has_cr
from pg_proc p where p.oid in ('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure, 'mfin.fn_mfin_import_stage_core(text,text,jsonb,boolean)'::regprocedure,
  'mfin.fn_mfin_import_stage(jsonb)'::regprocedure, 'mfin.fn_mfin_import_commit(jsonb)'::regprocedure) order by 1;

-- ── After applying ─────────────────────────────────────────────────────────

-- 1. Opening items whose posting date differs from their own date (imported after this file: dated before MFin's first
--    period, or in a migration run before its cut-over).
select 'AR' as kind, i.organization_id, i.invoice_number as number, i.invoice_date, i.due_date, i.posting_date, je.journal_date
from mfin.ar_invoice i left join mfin.journal_entry je on je.id = i.posted_journal_entry_id where i.posting_date <> i.invoice_date
union all
select 'AP', i.organization_id, i.internal_document_number, i.invoice_date, i.due_date, i.posting_date, je.journal_date
from mfin.ap_invoice i left join mfin.journal_entry je on je.id = i.posted_journal_entry_id where i.posting_date <> i.invoice_date
order by 2, 1, 3;

-- 2. Opening items of each migration run: all post on the run's cut-over date (expect zero rows).
select r.id as run_id, r.cutover_date, i.invoice_number, i.posting_date
from mfin.migration_run r join mfin.import_stage_job j on j.migration_run_id = r.id and j.import_type = 'open-ar' and j.status = 'COMMITTED'
join mfin.import_stage_row sr on sr.job_id = j.id join mfin.ar_invoice i on i.id = sr.record_id where i.posting_date <> r.cutover_date
union all
select r.id, r.cutover_date, i.internal_document_number, i.posting_date
from mfin.migration_run r join mfin.import_stage_job j on j.migration_run_id = r.id and j.import_type = 'open-ap' and j.status = 'COMMITTED'
join mfin.import_stage_row sr on sr.job_id = j.id join mfin.ap_invoice i on i.id = sr.record_id where i.posting_date <> r.cutover_date;
