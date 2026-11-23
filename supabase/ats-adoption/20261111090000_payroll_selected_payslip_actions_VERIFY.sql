-- supabase/ats-adoption/20261111090000_payroll_selected_payslip_actions_VERIFY.sql
-- READ ONLY. Expected after the PROPOSED file: three rows.
--   fn_wfo_approve_payslips, fn_wfo_publish_payslips: security_definer true, search_path wfo, pg_temp,
--     authenticated_exec true, anon_exec false, public_exec false
--   fn_payroll_selected_payslips_check: security_definer true, authenticated_exec false, anon_exec false, public_exec false
-- and ledger_row true.

select
  t.fn,
  p.prosecdef as security_definer,
  p.proconfig as config,
  has_function_privilege('authenticated', t.fn, 'EXECUTE') as authenticated_exec,
  has_function_privilege('anon', t.fn, 'EXECUTE') as anon_exec,
  coalesce((select bool_or(e.grantee = 0) from aclexplode(p.proacl) e where e.privilege_type = 'EXECUTE'), p.proacl is null) as public_exec,
  exists (select 1 from supabase_migrations.schema_migrations where version = '20261111090000') as ledger_row
from (values
  ('wfo.fn_wfo_approve_payslips(uuid, uuid[])'),
  ('wfo.fn_wfo_publish_payslips(uuid, uuid[])'),
  ('wfo.fn_payroll_selected_payslips_check(uuid, uuid[], text)')
) as t(fn)
left join pg_proc p on p.oid = to_regprocedure(t.fn)
order by 1;
