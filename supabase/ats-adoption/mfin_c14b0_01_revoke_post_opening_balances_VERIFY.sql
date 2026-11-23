-- Read-only verify for mfin_c14b0_01_revoke_post_opening_balances_PROPOSED.sql. Selects only; runs before or after applying.

-- 1. The function: body md5 (expect bb015ca7…) and who may execute it (after C14b-0: authenticated and anon false).
select p.oid::regprocedure as signature, md5(p.prosrc) as body_md5,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute,
       exists (select 1 from pg_roles where rolname = 'service_role') and has_function_privilege('service_role', p.oid, 'execute') as service_role_can_execute
from pg_proc p where p.oid = 'mfin.fn_mfin_post_opening_balances(jsonb)'::regprocedure;

-- 2. Every opening-balance journal, with what its lines touch. Expect control_lines = 0, foreign_account_lines = 0,
--    unpostable_lines = 0 for every row; anything else means the unvalidated function was used (see the header).
select je.organization_id, je.id as journal_entry_id, je.journal_number, je.journal_date, je.created_by,
       to_jsonb(je) ->> 'posted_at' as posted_at, je.reversal_journal_entry_id,
       count(l.id) as lines,
       count(*) filter (where a.control_account) as control_lines,
       count(*) filter (where a.id is null or c.legal_entity_id is distinct from ab.legal_entity_id) as foreign_account_lines,
       count(*) filter (where a.status <> 'ACTIVE' or not coalesce(a.allow_posting, false)) as unpostable_lines,
       count(*) filter (where l.customer_id is not null or l.vendor_id is not null) as party_lines
from mfin.journal_entry je
join mfin.accounting_book ab on ab.id = je.accounting_book_id
join mfin.journal_entry_line l on l.journal_entry_id = je.id
left join mfin.account a on a.id = l.account_id
left join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
where je.source_document_type = 'OPENING_BALANCE'
group by 1, 2, 3, 4, 5, 6, 7
order by je.organization_id, je.journal_date, je.journal_number;
