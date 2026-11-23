-- Read-only verify for mfin_c11_01_matching_engine_PROPOSED.sql. Selects only; safe in the SQL
-- Editor before or after applying (query 1 lists nothing before). The engine itself needs a
-- signed-in user: see mfin_c11_01_matching_engine_TEST.sql for a rolled-back run.

-- 1. C11's functions: definer, search_path, who can execute (the two normalizers: nobody).
select p.oid::regprocedure as signature, p.prosecdef as security_definer, p.provolatile, p.proconfig,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and p.proname in ('fn_mfin_bank_recon_start', 'fn_mfin_bank_recon_auto_match', 'fn_mfin_bank_recon_summary',
                                           'fn_mfin_recon_ref_tokens', 'fn_mfin_recon_words')
order by 1;

-- 2. The match-alignment trigger body: C7 = 422a42a2b592463472d8c4e8c064a435, C11 = 25a939b0d98191a586dfe4f2eb9558b6.
select md5(p.prosrc) as body_md5,
       case md5(p.prosrc) when '422a42a2b592463472d8c4e8c064a435' then 'C7 (before C11)'
                          when '25a939b0d98191a586dfe4f2eb9558b6' then 'C11' else 'UNKNOWN - drifted' end as version
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and p.proname = 'fn_mfin_guard_recon_match_alignment';

-- 3. C7's partial unique indexes (one CONFIRMED match per statement line and per GL line).
select indexname, indexdef from pg_indexes
where schemaname = 'mfin' and indexname in ('uq_mfin_recon_match_statement_line_confirmed', 'uq_mfin_recon_match_gl_line_confirmed');

-- 4. Preview on the C8 fixture, without running the engine: for each statement line, every
--    posted bank-GL line (same account and book, on or before 2026-02-28) with exactly the same
--    signed amount, and the date gap. Expect lines 1 and 2 to show one candidate each with gap 0
--    (R2) and lines 3 and 4 none.
select bsl.line_number, bsl.posting_date, bsl.amount, bsl.reference,
       v.journal_number, v.posting_date as gl_date, v.signed_amount as gl_amount,
       (bsl.posting_date - v.posting_date) as day_gap
from mfin.bank_statement_line bsl
join mfin.bank_statement bs on bs.id = bsl.statement_id
left join mfin.v_bank_gl_line v
       on v.bank_account_id = bs.bank_account_id and v.organization_id = bs.organization_id
      and v.posting_date <= date '2026-02-28' and v.signed_amount = bsl.amount
      and v.accounting_book_id = (select ab.id from mfin.accounting_book ab join mfin.bank_account ba on ba.legal_entity_id = ab.legal_entity_id
                                  where ba.id = bs.bank_account_id and ab.organization_id = bs.organization_id
                                    and ab.book_type = 'PRIMARY' and ab.status = 'ACTIVE' limit 1)
where bsl.statement_id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002'
order by bsl.line_number, v.posting_date;

-- 5. GL 1010 balance as of 2026-02-28 for the fixture account (the summary's G), and why the
--    difference will not be zero on the fixture: there is no opening-balance journal for 50,000.
select coalesce(sum(v.signed_amount), 0) as gl_balance_2026_02_28, count(*) as gl_lines
from mfin.v_bank_gl_line v
where v.bank_account_id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001' and v.posting_date <= date '2026-02-28';

-- 6. Saved reconciliations and their matches/events (expect none on the fixture unless someone
--    ran start outside the TEST script, which rolls back).
select r.id, r.organization_id, r.statement_id, r.period_end, r.status, r.auto_confirm_level, r.created_at,
       (select count(*) from mfin.bank_reconciliation_match m where m.reconciliation_id = r.id and m.status = 'CONFIRMED') as confirmed,
       (select count(*) from mfin.bank_reconciliation_match m where m.reconciliation_id = r.id and m.status = 'SUGGESTED') as suggested,
       (select count(*) from mfin.bank_reconciliation_event e where e.reconciliation_id = r.id) as events
from mfin.bank_reconciliation r
order by r.created_at desc;
