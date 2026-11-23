-- READ-ONLY. Run this file ONCE BEFORE applying file 41 and ONCE AFTER, and compare the two outputs: every row count and every md5 must be identical.
-- The md5 is over the ordered rows of each table with ONLY the columns file 41 adds (legal_entity_uuid, and currency_code on the two tables that had none) and the audit-stamp columns
-- (updated_at, updated_by, updated_by_auth_user_id: an existing audit trigger may restamp a row the backfill touches) removed. Nothing here writes.

select 'wfo_employee' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.employee_id), '')) as md5_untouched_columns from wfo.wfo_employee t
union all
select 'wfo_employee_compensation' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.employee_compensation_id), '')) as md5_untouched_columns from wfo.wfo_employee_compensation t
union all
select 'wfo_payroll_component_config' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id','currency_code'])::text, '|' order by t.config_id), '')) as md5_untouched_columns from wfo.wfo_payroll_component_config t
union all
select 'wfo_payroll_run' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.run_id), '')) as md5_untouched_columns from wfo.wfo_payroll_run t
union all
select 'wfo_payslip' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.payslip_id), '')) as md5_untouched_columns from wfo.wfo_payslip t
union all
select 'wfo_payslip_earning' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.earning_id), '')) as md5_untouched_columns from wfo.wfo_payslip_earning t
union all
select 'wfo_payslip_deduction' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.deduction_id), '')) as md5_untouched_columns from wfo.wfo_payslip_deduction t
union all
select 'wfo_payroll_calendar' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.calendar_id), '')) as md5_untouched_columns from wfo.wfo_payroll_calendar t
union all
select 'wfo_payroll_authority' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.authority_id), '')) as md5_untouched_columns from wfo.wfo_payroll_authority t
union all
select 'wfo_payroll_statutory_payment' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id','currency_code'])::text, '|' order by t.payment_id), '')) as md5_untouched_columns from wfo.wfo_payroll_statutory_payment t
union all
select 'wfo_payroll_statutory_filing' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.filing_id), '')) as md5_untouched_columns from wfo.wfo_payroll_statutory_filing t
order by 1;
