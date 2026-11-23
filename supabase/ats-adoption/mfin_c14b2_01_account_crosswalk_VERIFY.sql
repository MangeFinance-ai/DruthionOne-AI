-- Read-only verify for mfin_c14b2_01_account_crosswalk_PROPOSED.sql. Selects only; run after applying.

-- 1. Objects: functions (three RPCs for authenticated, helpers for nobody) and the table (RLS, SELECT only).
select p.oid::regprocedure as signature, p.prosecdef as security_definer, p.proconfig,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute, has_function_privilege('anon', p.oid, 'execute') as anon_can_execute
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and (p.proname like 'fn_mfin_crosswalk%' or p.proname like 'fn_mfin_guard_account_crosswalk%') order by 1;
select c.relrowsecurity as rls, (select count(*) from pg_policies where schemaname = 'mfin' and tablename = 'account_crosswalk') as policies,
       has_table_privilege('authenticated', c.oid, 'select') as auth_select, has_table_privilege('authenticated', c.oid, 'insert') as auth_insert,
       has_table_privilege('anon', c.oid, 'select') as anon_select
from pg_class c where c.oid = 'mfin.account_crosswalk'::regclass;

-- 2. Entries per organization, book and status.
select x.organization_id, to_jsonb(ab) ->> 'book_code' as book_code, x.status, count(*) as entries
from mfin.account_crosswalk x join mfin.accounting_book ab on ab.id = x.accounting_book_id
group by 1, 2, 3 order by 1, 2, 3;

-- 3. The review queue across organizations: UNMAPPED entries, and MAPPED entries whose account no longer accepts postings.
select x.organization_id, to_jsonb(ab) ->> 'book_code' as book_code, x.source_code, x.source_name, x.status, a.account_code, a.status as account_status,
       a.allow_posting, case when x.status = 'UNMAPPED' then 'UNMAPPED' else 'ACCOUNT_NO_LONGER_POSTABLE' end as reason
from mfin.account_crosswalk x join mfin.accounting_book ab on ab.id = x.accounting_book_id left join mfin.account a on a.id = x.account_id
where x.status = 'UNMAPPED' or (x.status = 'MAPPED' and (a.status <> 'ACTIVE' or not coalesce(a.allow_posting, false)))
order by 1, 2, upper(x.source_code);

-- 4. Integrity: every MAPPED entry points into its own book's chart (expect no rows).
select x.organization_id, x.source_code, a.account_code
from mfin.account_crosswalk x join mfin.accounting_book ab on ab.id = x.accounting_book_id
join mfin.account a on a.id = x.account_id join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
where c.legal_entity_id is distinct from ab.legal_entity_id or ab.organization_id <> x.organization_id;

-- 5. The audit trail.
select organization_id, occurred_at, actor, entity_id as book_id, detail from mfin.audit_event where event_type = 'CROSSWALK_SAVED' order by occurred_at desc limit 50;
