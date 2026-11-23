-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 17. THE ACCOUNTING PERIOD / FISCAL YEAR VOCABULARY.
--
-- "Must the period be OPEN before an invoice is created" cannot be answered
-- without knowing what OPEN is called -- and Stage 1c established that the
-- vocabulary is NOT established: status_code / opened_at / closed_at are on the
-- live tables, are displayed read-only, and were deliberately excluded from
-- every write contract for exactly this reason.
--
-- The CHECK rows are the only authoritative vocabulary. The VALUE_PRESENT rows
-- are a lower bound -- see the warning in file 15.
select 'CHECK_CONSTRAINT' as finding,
       c.relname          as table_name,
       con.conname        as item,
       pg_get_constraintdef(con.oid) as detail
from pg_constraint con
join pg_class c on c.oid = con.conrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and con.contype = 'c'
  and c.relname in ('accounting_period','fiscal_year')
union all
select 'VALUE_PRESENT', 'accounting_period', coalesce(status_code,'(null)'),
       count(*)::text || ' period(s) / '
         || count(*) filter (where opened_at is not null)::text || ' with opened_at / '
         || count(*) filter (where closed_at is not null)::text || ' with closed_at'
from druthion_test.accounting_period group by status_code
union all
select 'VALUE_PRESENT', 'fiscal_year', coalesce(status_code,'(null)'),
       count(*)::text || ' year(s) / '
         || count(*) filter (where opened_at is not null)::text || ' with opened_at / '
         || count(*) filter (where closed_at is not null)::text || ' with closed_at'
from druthion_test.fiscal_year group by status_code
order by 1, 2, 3;
