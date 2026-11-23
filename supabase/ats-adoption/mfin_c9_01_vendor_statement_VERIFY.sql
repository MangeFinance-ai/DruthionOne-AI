-- Read-only verify for mfin_c9_01_vendor_statement_PROPOSED.sql. Selects only; safe in the SQL Editor
-- before or after applying. (fn_mfin_vendor_statement itself needs an authenticated session, so it
-- cannot be called from the SQL Editor; query 4 gives the number it should return.)

-- 1. The interface row (expect one row after applying, none before).
select ai.interface_code, ai.interface_name, ai.route, ai.component_key, ai.display_order, ai.status, am.module_code
from admin.application_interface ai
join admin.application_module am on am.module_id = ai.module_id
where ai.interface_code in ('MFIN_MI_STATEMENT', 'MFIN_MO_STATEMENT')
order by ai.interface_code;

-- 2. Grants, side by side with C4's (expect the same matrix, AR_ADMIN <-> AP_ADMIN).
select ai.interface_code, r.role_code::text as role_code, array_agg(distinct p.privilege_code::text order by p.privilege_code::text) as privileges
from admin.role_interface_privilege rip
join admin.application_interface ai on ai.interface_id = rip.interface_id
join admin.role r on r.role_id = rip.role_id
join admin.privilege p on p.privilege_id = rip.privilege_id
where ai.interface_code in ('MFIN_MI_STATEMENT', 'MFIN_MO_STATEMENT') and rip.status = true
group by ai.interface_code, r.role_code
order by r.role_code, ai.interface_code;

-- 3. Function attributes and execute grants.
select p.oid::regprocedure as signature, p.prosecdef as security_definer, p.provolatile as volatility, p.proconfig,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and p.proname in ('fn_mfin_customer_statement', 'fn_mfin_vendor_statement');

-- 4. Expected closingBalance per vendor with no date filter: posted bills - posted credit notes -
--    posted payments, voided documents netting to zero. Compare with
--    fn_mfin_vendor_statement(vendor_id, null, current_date)->>'closingBalance' from the app.
select v.organization_id, v.vendor_name, v.id as vendor_id,
       coalesce(b.amount, 0) - coalesce(c.amount, 0) - coalesce(pm.amount, 0) as expected_closing_balance
from mfin.vendor v
left join (select vendor_id, sum(total_txn_amount) amount from mfin.ap_invoice
           where status = 'ACTIVE' and status_code = 'POSTED' and posted_journal_entry_id is not null
             and invoice_date <= current_date group by vendor_id) b on b.vendor_id = v.id
left join (select vendor_id, sum(total_txn_amount) amount from mfin.ap_credit_note
           where status = 'ACTIVE' and status_code = 'POSTED' and posted_journal_entry_id is not null
             and credit_date <= current_date group by vendor_id) c on c.vendor_id = v.id
left join (select vendor_id, sum(transaction_amount) amount from mfin.payment
           where status = 'ACTIVE' and status_code = 'POSTED' and posted_journal_entry_id is not null
             and payment_date <= current_date group by vendor_id) pm on pm.vendor_id = v.id
where b.amount is not null or c.amount is not null or pm.amount is not null
order by v.organization_id, v.vendor_name;
