-- Stage 2: payslip read exposure discovery. READ ONLY; run in the Supabase SQL Editor.
-- Save the result sets with project/date. This file does not alter policies or grants.

-- 1. RLS enabled/forced state for each payroll relation in scope.
with expected(table_name) as (
  values ('wfo_payslip'), ('wfo_payslip_earning'), ('wfo_payslip_deduction'),
         ('wfo_payroll_run'), ('wfo_payroll_component_config')
)
select e.table_name, c.oid is not null as relation_exists,
       c.relrowsecurity as rls_enabled, c.relforcerowsecurity as rls_forced,
       pg_get_userbyid(c.relowner) as owner
from expected e
left join pg_namespace n on n.nspname = 'wfo'
left join pg_class c on c.relnamespace = n.oid and c.relname = e.table_name
order by e.table_name;

-- 2. All policies, including permissive/restrictive mode, command, roles, USING and WITH CHECK.
select schemaname, tablename, policyname, permissive, roles, cmd, qual, with_check
from pg_policies
where schemaname = 'wfo'
  and tablename in ('wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction',
                    'wfo_payroll_run', 'wfo_payroll_component_config')
order by tablename, policyname;

-- 3. Column inventory for validating policy predicates and parent/child relationships.
select table_schema, table_name, ordinal_position, column_name, data_type, udt_name,
       is_nullable, column_default
from information_schema.columns
where table_schema = 'wfo'
  and table_name in ('wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction',
                     'wfo_payroll_run', 'wfo_payroll_component_config')
order by table_name, ordinal_position;

-- 4. FK/constraint definitions relevant to employee ownership and published status.
select n.nspname as schema_name, t.relname as table_name, con.conname,
       con.contype, con.convalidated, pg_get_constraintdef(con.oid, true) as definition
from pg_constraint con
join pg_class t on t.oid = con.conrelid
join pg_namespace n on n.oid = t.relnamespace
where n.nspname = 'wfo'
  and t.relname in ('wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction',
                    'wfo_payroll_run', 'wfo_payroll_component_config')
order by t.relname, con.conname;

-- 5. Effective table grants (RLS does not revoke table privileges).
select table_schema, table_name, grantee, privilege_type, is_grantable
from information_schema.table_privileges
where table_schema = 'wfo'
  and table_name in ('wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction',
                     'wfo_payroll_run', 'wfo_payroll_component_config')
order by table_name, grantee, privilege_type;
