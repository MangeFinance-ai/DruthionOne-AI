-- Read-only verify for mfin_jb_01_batch_review_PROPOSED.sql (JB-01). Writes nothing.
-- Run in the Supabase SQL Editor AFTER the owner has applied JB-01.

-- 1. The three functions exist and are executable by authenticated only.
select p.proname,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') as authenticated_can_execute,
       has_function_privilege('anon',          p.oid, 'EXECUTE') as anon_can_execute,
       p.prosecdef as security_definer,
       p.proconfig as fixed_search_path
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin'
  and p.proname in ('fn_mfin_batch_review_summary', 'fn_mfin_review_posting_batch', 'fn_mfin_posting_batch_json')
order by 1;

-- 2. The review gate and the new JSON keys are in place.
select pg_get_functiondef('mfin.fn_mfin_review_posting_batch(uuid,text,text)'::regprocedure) like '%balanced_batch%' as review_gate_present,
       pg_get_functiondef('mfin.fn_mfin_posting_batch_json(uuid)'::regprocedure) like '%reviewState%'            as json_has_review_state;

-- 3. Nothing was posted or rewritten: journals, lines and batches are untouched.
--    (Compare with the same counts taken before applying.)
select (select count(*) from mfin.journal_entry)      as journals,
       (select count(*) from mfin.journal_entry_line) as journal_lines,
       (select count(*) from mfin.posting_batch)      as batches,
       (select count(*) from mfin.posting_batch_review) as reviews;

-- 4. Every posted journal balances (the rule the review gate enforces).
select count(*) as unbalanced_journals
from (select je.id from mfin.journal_entry je
      join mfin.journal_entry_line l on l.journal_entry_id = je.id and l.status = 'ACTIVE'
      where je.status = 'ACTIVE' group by je.id
      having sum(l.debit_amount) <> sum(l.credit_amount)) x;

-- 5. Batches that span more than one accounting period (expected 0 today).
select count(*) as multi_period_batches
from (select posting_batch_id from mfin.journal_entry
      where posting_batch_id is not null group by 1 having count(distinct accounting_period_id) > 1) y;
