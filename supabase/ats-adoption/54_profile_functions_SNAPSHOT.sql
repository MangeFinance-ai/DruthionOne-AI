-- READ-ONLY. File 54 touches no table, so there is nothing to checksum. Run this ONCE BEFORE and ONCE AFTER applying file 54:
-- BEFORE: the two stored bodies must hash to the file-27 values below and the new functions must not exist. AFTER: the routed and fixed bodies, and all new functions present.
select 'fn_wfo_set_employee_compensation' as function, md5(prosrc) as stored_body_md5, '94706d19e087a09a462b494f5964ec9a' as file_27_md5, '4673961281f498b83f8fbd7d53d7ebba' as file_54_md5 from pg_proc where oid = to_regprocedure('wfo.fn_wfo_set_employee_compensation(uuid,date,text,jsonb)')
union all
select 'fn_wfo_employee_pay_status', md5(prosrc), '9612a7e0507a0a31eeae687a82a8ec91', '1bb774a0adab31b09a53fdb4ddf633d8' from pg_proc where oid = to_regprocedure('wfo.fn_wfo_employee_pay_status(bigint)');
select count(*) as new_functions_present from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'wfo'
  and p.proname in ('fn_profile_completion', 'fn_employee_benefits_summary', 'fn_employee_compensation_get', 'fn_employee_compensation_save', 'fn_employee_compensation_history', 'fn_compensation_dashboard', 'fn_wfo_current_pay_lines');
