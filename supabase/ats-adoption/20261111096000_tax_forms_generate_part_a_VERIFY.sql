-- supabase/ats-adoption/20261111096000_tax_forms_generate_part_a_VERIFY.sql
-- READ ONLY. Expected after the PROPOSED file: one row: security_definer true, authenticated_exec true, anon_exec false, allows_part_a true, ledger_row true.

select
  p.prosecdef as security_definer,
  has_function_privilege('authenticated', p.oid, 'EXECUTE') as authenticated_exec,
  has_function_privilege('anon', p.oid, 'EXECUTE') as anon_exec,
  position('IN_FORM16_A' in p.prosrc) > 0 as allows_part_a,
  exists (select 1 from supabase_migrations.schema_migrations where version = '20261111096000') as ledger_row
from pg_proc p
where p.oid = to_regprocedure('wfo.fn_wfo_register_generated_tax_form(jsonb)');
