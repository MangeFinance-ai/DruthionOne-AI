-- supabase/ats-adoption/20261111092000_bulk_selected_decisions_VERIFY.sql
-- READ ONLY. Expected after the PROPOSED file: four rows.
--   the three wrappers: security_definer true, authenticated_exec true, anon_exec false, public_exec false
--   admin.fn_bulk_selection_check: security_definer true, authenticated_exec false, anon_exec false, public_exec false
-- and ledger_row true on every row.

select
  t.fn,
  p.prosecdef as security_definer,
  p.proconfig as config,
  has_function_privilege('authenticated', t.fn, 'EXECUTE') as authenticated_exec,
  has_function_privilege('anon', t.fn, 'EXECUTE') as anon_exec,
  coalesce((select bool_or(e.grantee = 0) from aclexplode(p.proacl) e where e.privilege_type = 'EXECUTE'), p.proacl is null) as public_exec,
  exists (select 1 from supabase_migrations.schema_migrations where version = '20261111092000') as ledger_row
from (values
  ('wfo.fn_review_timesheets(uuid[], text, text)'),
  ('wfo.fn_decide_leave_requests(uuid[], text, text)'),
  ('mfin.fn_mfin_void_invoices(jsonb)'),
  ('admin.fn_bulk_selection_check(uuid[], integer)')
) as t(fn)
left join pg_proc p on p.oid = to_regprocedure(t.fn)
order by 1;
