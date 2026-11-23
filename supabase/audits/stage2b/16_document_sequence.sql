-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 16. IS document_sequence WIRED TO ANYTHING?
--
-- The repository ADMINISTERS this table (Stage 1c gave it a screen) and NOTHING
-- READS IT. No code anywhere assembles a number from prefix + padding +
-- next_number, and the admin screen deliberately renders no specimen because the
-- ORDER of those parts is established nowhere.
--
-- If no function appears below, invoice_number is NOT generated today, and
-- "generate it" is a feature somebody must design -- not a wiring job.
--
-- Three findings in one result set, distinguished by `finding`.
select 'FUNCTION_USING_SEQUENCE' as finding,
       n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' as item,
       case when p.prosecdef then 'DEFINER' else 'INVOKER' end as detail
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname not in ('pg_catalog','information_schema')
  and p.prokind = 'f' and p.prosrc ilike '%document_sequence%'
union all
select 'SEQUENCE_ROW',
       ds.document_type_code,
       'prefix=' || coalesce(ds.prefix,'(null)')
         || ' suffix=' || coalesce(ds.suffix,'(null)')
         || ' next=' || coalesce(ds.next_number::text,'(null)')
         || ' pad=' || coalesce(ds.padding_length::text,'(null)')
         || ' reset=' || coalesce(ds.reset_frequency,'(null)')
         || ' status=' || coalesce(ds.status::text,'(null)')
from druthion_test.document_sequence ds
union all
select 'NATIVE_SEQUENCE_OBJECT', c.relname, 'a second numbering path, if anything uses it'
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and c.relkind = 'S'
  and (c.relname ilike '%invoice%' or c.relname ilike '%document%' or c.relname ilike '%number%')
order by 1, 2;
