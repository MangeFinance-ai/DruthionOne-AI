-- Read-only verify for mfin_c14b6_01_retire_old_import_PROPOSED.sql. Selects only; run before (expect the preflight's
-- conditions) and after applying.

-- 1. The flag, and whether the preflight would pass.
select ai.interface_code, ai.component_key, ai.component_key = 'mfin.administration.import_center' as frontend_flag_set
from admin.application_interface ai where ai.interface_code = 'MFIN_ADM_IMPORT';

-- 2. Who can execute the old and the staged functions (after applying: the two old ones false for anon and authenticated).
select p.oid::regprocedure as signature,
       has_function_privilege('anon', p.oid, 'execute') as anon, has_function_privilege('authenticated', p.oid, 'execute') as authenticated,
       has_function_privilege('service_role', p.oid, 'execute') as service_role
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and p.proname in ('fn_mfin_import_run', 'fn_mfin_post_opening_balances', 'fn_mfin_import_stage', 'fn_mfin_import_commit',
                                           'fn_mfin_import_discard', 'fn_mfin_post_opening_balances_staged')
order by 1;

-- 3. The last old-path imports (import_job rows not created by a staged commit), to see when the old screen was last used.
select ij.organization_id, to_jsonb(ij) ->> 'created_at' as created_at, to_jsonb(ij) ->> 'entity_code' as entity_code, to_jsonb(ij) ->> 'status_code' as status_code
from mfin.import_job ij
where not exists (select 1 from mfin.import_stage_job j where j.import_job_id = ij.id)
order by 2 desc nulls last limit 20;
