-- Rollback of 20261103223000: drops the four WFO code value policies. MFIN policies are untouched.
begin;
drop policy if exists wfo_code_value_select on admin.code_value;
drop policy if exists wfo_code_value_insert on admin.code_value;
drop policy if exists wfo_code_value_update on admin.code_value;
drop policy if exists wfo_code_value_delete on admin.code_value;
notify pgrst, 'reload schema';
commit;
