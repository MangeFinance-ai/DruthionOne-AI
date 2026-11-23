-- READ-ONLY. Run ONCE BEFORE applying file 42 and ONCE AFTER; every count and md5 must be identical (the md5 is over the ordered rows with ONLY the columns file 42 adds removed;
-- updated_at, updated_by and updated_by_auth_user_id are also removed because an audit trigger may restamp a row the backfill touches). Nothing here writes.

select 'wfo_employee' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['worker_type','us_tax_class','tax_residence_state','legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.employee_id), '')) as md5_untouched_columns from wfo.wfo_employee t
union all
select 'wfo_employee_tax_profile' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['country_code','effective_from','effective_to','filing_status','w4_step2_multiple_jobs','w4_dependents_amount','w4_other_income','w4_deductions','w4_extra_withholding','state_code','state_election_percent','pf_eligible','esi_eligible','pt_state_code','nps_opt_in','legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.tax_profile_id), '')) as md5_untouched_columns from wfo.wfo_employee_tax_profile t
union all
select 'wfo_employee_bank_account' as table_name, count(*) as row_count, md5(coalesce(string_agg((to_jsonb(t) - array['country_code','routing_number_enc','routing_last4','account_type','legal_entity_uuid','updated_at','updated_by','updated_by_auth_user_id'])::text, '|' order by t.bank_account_id), '')) as md5_untouched_columns from wfo.wfo_employee_bank_account t
order by 1;
