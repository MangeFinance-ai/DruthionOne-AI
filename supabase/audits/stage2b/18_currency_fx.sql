-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 18. CURRENCY AND FX.
--
-- accounting_book.functional_currency_code is already verified live schema that
-- Stage 1c reads -- real evidence that functional currency is a property of the
-- BOOK, not something a user types on an invoice.
--
-- What is NOT established is where an exchange RATE comes from. If no
-- FX_RATE_CANDIDATE row appears, there is no rate table, and exchange_rate on an
-- invoice has no source other than the user -- a product decision, not a wiring
-- decision.
select 'BOOK_FUNCTIONAL_CURRENCY' as finding,
       coalesce(ab.functional_currency_code,'(null)') as item,
       count(*)::text || ' accounting book(s)' as detail
from druthion_test.accounting_book ab
group by ab.functional_currency_code
union all
select 'FX_RATE_CANDIDATE', c.relname,
       coalesce((select string_agg(a.attname, ', ' order by a.attnum)
                 from pg_attribute a
                 where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped), '')
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and c.relkind in ('r','p','v','m')
  and (c.relname ilike '%exchange%' or c.relname ilike '%fx%'
       or (c.relname ilike '%rate%' and c.relname not ilike '%tax%'))
union all
select 'CURRENCY_TABLE_COLUMN', a.attname, format_type(a.atttypid, a.atttypmod)
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
where n.nspname = 'druthion_test' and c.relname = 'currency'
order by 1, 2;
