-- supabase/ats-adoption/20261111091000_payroll_single_payslip_approver_VERIFY.sql
-- READ ONLY. Expected after the PROPOSED file: org_admin_exception true, security_definer true, authenticated_exec true,
-- anon_exec false, public_exec false, ledger_row true, md5 different from 0c8d4bdf4e1359d479726279f679d43c (the file-13 value).

select
  position('ORG_ADMIN' in pg_get_functiondef(p.oid)) > 0 as org_admin_exception,
  p.prosecdef as security_definer,
  p.proconfig as config,
  has_function_privilege('authenticated', p.oid, 'EXECUTE') as authenticated_exec,
  has_function_privilege('anon', p.oid, 'EXECUTE') as anon_exec,
  coalesce((select bool_or(e.grantee = 0) from aclexplode(p.proacl) e where e.privilege_type = 'EXECUTE'), p.proacl is null) as public_exec,
  md5(p.prosrc) as md5,
  exists (select 1 from supabase_migrations.schema_migrations where version = '20261111091000') as ledger_row
from pg_proc p
where p.oid = 'wfo.fn_wfo_approve_payslip(uuid)'::regprocedure;
