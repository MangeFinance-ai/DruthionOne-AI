-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 08. FUNCTIONS / RPCs REFERENCING THE INVOICE OR ALLOCATION TABLES.
--
-- A trusted create-invoice RPC may ALREADY EXIST. If it does, the frontend
-- contract is "call that function", not "insert these columns", and most of the
-- column classification is moot. This file says whether one exists and what its
-- signature and security mode are; file 09 shows what it does.
--
-- Searched across every schema, not just druthion_test -- a definer function in
-- another schema can write these tables just as well.
select n.nspname   as schema,
       p.proname   as function_name,
       pg_get_function_identity_arguments(p.oid) as args,
       case when p.prosecdef then 'DEFINER' else 'INVOKER' end as security,
       pg_get_function_result(p.oid) as returns,
       coalesce(array_to_string(p.proconfig, ', '), '') as config
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname not in ('pg_catalog','information_schema')
  and p.prokind = 'f'
  and (p.prosrc ilike '%ar_invoice%' or p.prosrc ilike '%ap_invoice%'
    or p.prosrc ilike '%payment_allocation%' or p.prosrc ilike '%receipt_allocation%')
order by 1, 2;
