-- Read-only verify for mfin_c14b6f_01_import_center_flag_PROPOSED.sql. Selects only; run before and after.

-- 1. The row (expect component_key 'mfin.administration.import_center' after applying; route unchanged).
select interface_code, route, component_key, is_navigable, status,
       component_key = 'mfin.administration.import_center' as import_center_flag_set
from admin.application_interface where interface_code = 'MFIN_ADM_IMPORT';

-- 2. Whether C14b-6 is applied yet (expect true until it is: the old path is still executable).
select has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') as old_import_still_executable;
