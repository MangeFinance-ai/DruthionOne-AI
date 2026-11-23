-- Read-only. Run after file 27. Every row should say ok = true; the last two result sets are for the owner to read.
select 'tables exist with RLS' as check_name, count(*) = 2 and bool_and(c.relrowsecurity) as ok
from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'wfo' and c.relname in ('wfo_employee_bank_account', 'wfo_employee_tax_profile');

select 'ciphertext columns not readable by authenticated or anon' as check_name,
  not (has_column_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'account_number_enc', 'select') or has_column_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'number_fingerprint', 'select')
    or has_column_privilege('authenticated', 'wfo.wfo_employee_tax_profile', 'pan_enc', 'select') or has_column_privilege('anon', 'wfo.wfo_employee_bank_account', 'account_number_enc', 'select')
    or has_column_privilege('anon', 'wfo.wfo_employee_tax_profile', 'pan_enc', 'select')) as ok;

select 'no direct writes on the new tables' as check_name,
  not (has_any_column_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'insert,update') or has_table_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'delete')
    or has_any_column_privilege('authenticated', 'wfo.wfo_employee_tax_profile', 'insert,update') or has_table_privilege('authenticated', 'wfo.wfo_employee_tax_profile', 'delete')
    or has_any_column_privilege('anon', 'wfo.wfo_employee_bank_account', 'insert,update,select') or has_any_column_privilege('anon', 'wfo.wfo_employee_tax_profile', 'insert,update,select')) as ok;

select p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' as function_name, p.prosecdef as security_definer, p.proconfig as fixed_search_path,
  has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute, has_function_privilege('anon', p.oid, 'execute') as anon_can_execute,
  (p.prosecdef and p.proconfig is not null and has_function_privilege('authenticated', p.oid, 'execute') and not has_function_privilege('anon', p.oid, 'execute')) as ok
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'wfo' and p.proname in ('fn_wfo_is_own_employee', 'fn_wfo_save_employee_bank_account', 'fn_wfo_save_employee_tax_profile', 'fn_wfo_set_employee_compensation', 'fn_wfo_employee_pay_status')
order by 1;

-- Policies created or replaced (expect 5 on each new table, and "fn_wfo_is_own_employee" in the compensation insert and update policies).
select tablename, policyname, permissive, cmd, roles, qual, with_check
from pg_policies where schemaname = 'wfo' and tablename in ('wfo_employee_bank_account', 'wfo_employee_tax_profile', 'wfo_employee_compensation') order by tablename, policyname;

select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102100000' and name = 'payroll_people_data') as ok;

-- WHO CAN WRITE wfo_employee_compensation TODAY (table API, through the policies): every role holding CREATE, UPDATE, DELETE or FULL_ACCESS on WFO_HR_EMP_COMPENSATION, with who holds it.
-- FULL_ACCESS expands to CREATE, READ, UPDATE, DELETE and APPROVE in production. The "own record" rule now applies to all of them.
select r.role_code, r.role_name, coalesce(o.organization_code, 'global') as organization, string_agg(distinct p.privilege_code, ', ' order by p.privilege_code) as privileges,
  (select count(distinct ur.auth_user_id) from admin.user_role ur where ur.role_id = r.role_id and ur.status) as users_holding_role
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'WFO_HR_EMP_COMPENSATION'
join admin.privilege p on p.privilege_id = rip.privilege_id and p.privilege_code in ('FULL_ACCESS', 'CREATE', 'UPDATE', 'DELETE')
left join admin.organization o on o.organization_id = r.organization_id
where rip.status and rip.effect = 'ALLOW'
group by r.role_id, r.role_code, r.role_name, o.organization_code order by r.role_code;
