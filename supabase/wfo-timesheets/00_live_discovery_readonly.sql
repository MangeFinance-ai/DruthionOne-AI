-- WFO Timesheets Phase 0 discovery. READ ONLY; run in the Supabase SQL Editor.
-- The result sets below inspect live catalog state and never rely on this checkout's migrations.
-- Run the entire file and save all result sets with the date/project identifier.

-- 1. Candidate tables: timesheet, leave, holiday, payroll, organization, employee.
select n.nspname as schema_name, c.relname as table_name, c.relkind,
       c.relrowsecurity as rls_enabled, c.relforcerowsecurity as rls_forced
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where c.relkind in ('r','p','v','m')
  and (c.relname ilike '%timesheet%' or c.relname ilike '%leave%'
       or c.relname ilike '%holiday%' or c.relname ilike '%payroll%'
       or (n.nspname = 'admin' and c.relname = 'organization')
       or (n.nspname = 'wfo' and c.relname ilike '%employee%'))
order by n.nspname, c.relname;

-- 2. Columns on the same candidate set, including manager/status and timezone columns.
select c.table_schema, c.table_name, c.ordinal_position, c.column_name,
       c.data_type, c.udt_name, c.is_nullable, c.column_default,
       c.numeric_precision, c.numeric_scale
from information_schema.columns c
where c.table_schema not in ('pg_catalog','information_schema')
  and (c.table_name ilike '%timesheet%' or c.table_name ilike '%leave%'
       or c.table_name ilike '%holiday%' or c.table_name ilike '%payroll%'
       or (c.table_schema = 'admin' and c.table_name = 'organization')
       or (c.table_schema = 'wfo' and c.table_name ilike '%employee%'))
order by c.table_schema, c.table_name, c.ordinal_position;

-- 3. Constraints, including their definitions and validation state.
select n.nspname as schema_name, t.relname as table_name, con.conname,
       con.contype, con.convalidated, pg_get_constraintdef(con.oid, true) as definition
from pg_constraint con join pg_class t on t.oid = con.conrelid
join pg_namespace n on n.oid = t.relnamespace
where t.relname ilike '%timesheet%' or t.relname ilike '%leave%'
   or t.relname ilike '%holiday%' or t.relname ilike '%payroll%'
   or (n.nspname = 'admin' and t.relname = 'organization')
   or (n.nspname = 'wfo' and t.relname ilike '%employee%')
order by n.nspname, t.relname, con.conname;

-- 4. Triggers on those tables, with trigger function definitions and fingerprints.
select tn.nspname as table_schema, t.relname as table_name, tr.tgname,
       pg_get_triggerdef(tr.oid, true) as trigger_definition,
       pn.nspname as function_schema, p.proname as function_name,
       md5(pg_get_functiondef(p.oid)) as function_md5,
       pg_get_functiondef(p.oid) as function_definition
from pg_trigger tr join pg_class t on t.oid = tr.tgrelid
join pg_namespace tn on tn.oid = t.relnamespace
join pg_proc p on p.oid = tr.tgfoid join pg_namespace pn on pn.oid = p.pronamespace
where not tr.tgisinternal and (t.relname ilike '%timesheet%' or t.relname ilike '%leave%'
   or t.relname ilike '%holiday%' or t.relname ilike '%payroll%')
order by tn.nspname, t.relname, tr.tgname;

-- 5. RLS policies.
select schemaname, tablename, policyname, permissive, roles, cmd,
       qual, with_check
from pg_policies
where tablename ilike '%timesheet%' or tablename ilike '%leave%'
   or tablename ilike '%holiday%' or tablename ilike '%payroll%'
order by schemaname, tablename, policyname;

-- 6. Table/sequence grants on candidate tables.
select table_schema, table_name, grantee, privilege_type, is_grantable
from information_schema.table_privileges
where table_schema not in ('pg_catalog','information_schema')
  and (table_name ilike '%timesheet%' or table_name ilike '%leave%'
       or table_name ilike '%holiday%' or table_name ilike '%payroll%')
order by table_schema, table_name, grantee, privilege_type;

-- 7. Functions whose names or definitions refer to timesheet/leave/payroll workflows.
-- Includes full definition plus md5 for reliable comparison with repository SQL.
select n.nspname as function_schema, p.proname as function_name,
       pg_get_function_identity_arguments(p.oid) as identity_arguments,
       pg_get_function_result(p.oid) as result_type,
       p.prosecdef as security_definer, p.proconfig as function_settings,
       md5(pg_get_functiondef(p.oid)) as function_md5,
       pg_get_functiondef(p.oid) as function_definition
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname not in ('pg_catalog','information_schema')
  and (p.proname ilike '%timesheet%' or p.proname ilike '%leave%'
       or p.proname ilike '%holiday%' or p.proname ilike '%payroll%')
order by n.nspname, p.proname, pg_get_function_identity_arguments(p.oid);

-- 7b. Function EXECUTE grants, including inherited/default ACL state where visible.
select n.nspname as function_schema, p.proname as function_name,
       pg_get_function_identity_arguments(p.oid) as identity_arguments,
       coalesce(grantee.rolname, 'PUBLIC') as grantee,
       a.privilege_type, a.is_grantable
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
left join pg_roles grantee on grantee.oid = a.grantee
where n.nspname not in ('pg_catalog','information_schema')
  and (p.proname ilike '%timesheet%' or p.proname ilike '%leave%'
       or p.proname ilike '%holiday%' or p.proname ilike '%payroll%')
order by n.nspname, p.proname, pg_get_function_identity_arguments(p.oid), grantee.rolname;

-- 8. Candidate interface metadata/routes.
select interface_id, interface_code, interface_name, route, component_key, status
from admin.application_interface
where interface_code ilike '%TIMESHEET%' or interface_code ilike '%LEAVE%'
   or route ilike '%timesheet%' or route ilike '%leave%'
order by interface_code;

-- 9. Employee manager/status and organization timezone fields (explicitly visible even if null).
select table_schema, table_name, column_name, data_type, is_nullable
from information_schema.columns
where (table_schema = 'wfo' and table_name = 'wfo_employee'
       and (column_name ilike '%manager%' or column_name ilike '%status%'
            or column_name ilike '%active%' or column_name ilike '%timezone%'
            or column_name ilike '%time_zone%'))
   or (table_schema = 'admin' and table_name = 'organization'
       and (column_name ilike '%timezone%' or column_name ilike '%time_zone%'))
order by table_schema, table_name, ordinal_position;

-- 10. Payroll period/batch/payslip candidates and leave type/request/holiday candidates
-- are already fully described in result sets 1-3; this compact inventory helps confirm names.
select table_schema, table_name
from information_schema.tables
where table_schema not in ('pg_catalog','information_schema')
  and (table_name ilike '%payroll%' or table_name ilike '%payslip%'
       or table_name ilike '%leave%' or table_name ilike '%holiday%')
order by table_schema, table_name;
