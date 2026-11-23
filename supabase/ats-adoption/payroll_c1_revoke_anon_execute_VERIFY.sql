-- supabase/ats-adoption/payroll_c1_revoke_anon_execute_VERIFY.sql
-- READ ONLY. Run after payroll_c1_revoke_anon_execute_REVIEW.sql (or its rollback).
--
-- Expected after the REVIEW file:
--   the five Section A functions: anon_exec false, public_exec false, authenticated_exec true, md5_unchanged true
--   wfo.fn_decide_timesheet:      anon_exec false, public_exec false, authenticated_exec false (true if Section B was removed)
-- The last column prints fn_decide_timesheet's body once, so its guards can be reviewed.

select
  t.fn,
  has_function_privilege('anon', t.fn, 'EXECUTE')          as anon_exec,
  coalesce((select bool_or(e.grantee = 0) from pg_proc p, aclexplode(p.proacl) e
            where p.oid = to_regprocedure(t.fn) and e.privilege_type = 'EXECUTE'),
           (select p.proacl is null from pg_proc p where p.oid = to_regprocedure(t.fn))) as public_exec,
  has_function_privilege('authenticated', t.fn, 'EXECUTE') as authenticated_exec,
  (select md5(p.prosrc) from pg_proc p where p.oid = to_regprocedure(t.fn)) = t.audited_md5 as md5_unchanged,
  case when t.fn like 'wfo.fn_decide_timesheet%' then (select pg_get_functiondef(to_regprocedure(t.fn))) end as body_for_review
from (values
  ('mfin.fn_mfin_bank_account_reveal(uuid)',                  'aa2ab9ea216358abaf8952746a25ec4f'),
  ('mfin.fn_mfin_bank_account_save(jsonb, uuid)',             '9c1e3ee4ee4cd3965ac90d4fd92fc147'),
  ('mfin.fn_mfin_bank_account_set_status(uuid, text, text)',  '6f681916c3e83f2aba36021e4d4ccbb3'),
  ('mfin.fn_mfin_import_bank_accounts(text, jsonb, boolean)', '4de16b2b4c6a6b4a9e6a04a75a73e3df'),
  ('wfo.fn_my_leave_dashboard()',                             '8d773657f6cae2764094b888135fbc18'),
  ('wfo.fn_decide_timesheet(uuid, text, text)',               '1a889b3d18abdd8055211a98a184ad54')
) as t(fn, audited_md5)
order by 1;
