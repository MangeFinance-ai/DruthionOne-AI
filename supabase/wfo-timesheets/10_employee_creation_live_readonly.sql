-- READ ONLY. discovery-all.csv filters the main functions array to timesheet/leave/payroll;
-- this supplemental inventory checks employee creation and every legacy identity overload.
with signatures(signature) as (values
  ('wfo.fn_hire_employee(jsonb)'),
  ('wfo.fn_provision_employee(jsonb)'),
  ('wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)'),
  ('wfo.fn_link_employee_login(uuid,bigint)'),
  ('wfo.fn_eligible_app_users_for_employee(text)'),
  ('admin.fn_assign_access(bigint[],bigint[],bigint)'),
  ('admin.fn_assign_access(uuid[],bigint[],bigint)'),
  ('admin.fn_remove_access(bigint,bigint,bigint)'),
  ('admin.fn_remove_access(uuid,bigint,bigint)')
), resolved as (
  select signature, to_regprocedure(signature) as proc from signatures
)
select r.signature,
       case when r.proc is null then null else md5(pg_get_functiondef(p.oid)) end as function_md5,
       case when r.proc is null then null else pg_get_functiondef(p.oid) end as function_definition,
       p.prosecdef as security_definer, p.proconfig as function_settings
from resolved r left join pg_proc p on p.oid = r.proc
order by r.signature;

select table_schema, table_name, column_name, data_type, is_nullable
from information_schema.columns
where (table_schema='admin' and table_name='app_user')
   or (table_schema='wfo' and table_name='wfo_employee' and column_name in ('app_user_id','auth_user_id'))
   or (table_schema='admin' and table_name='user_organization' and column_name in ('user_id','auth_user_id','organization_id'))
order by table_schema, table_name, ordinal_position;

-- All overloads of the two access routines whose captured numeric signatures may mismatch the current Auth UUID callers.
select n.nspname as function_schema, p.proname as function_name,
       pg_get_function_identity_arguments(p.oid) as identity_arguments,
       md5(pg_get_functiondef(p.oid)) as function_md5,
       pg_get_functiondef(p.oid) as function_definition
from pg_proc p join pg_namespace n on n.oid=p.pronamespace
where (n.nspname='admin' and p.proname in ('fn_assign_access','fn_remove_access'))
order by p.proname, pg_get_function_identity_arguments(p.oid);

-- ── Added 2026-10-23 for the employee-creation proposal (Part 5). Still read only. ─────────────────────────────
-- Save each result set to supabase/wfo-timesheets/discovery-output/10_employee_creation-<n>.csv.

-- A. Every overload of the creation / login routines by NAME (the signatures above may not be the live ones).
select n.nspname as function_schema, p.proname as function_name,
       pg_get_function_identity_arguments(p.oid) as identity_arguments,
       md5(pg_get_functiondef(p.oid)) as function_md5, p.prosecdef as security_definer, p.proconfig as function_settings,
       pg_get_functiondef(p.oid) as function_definition
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'wfo' and p.proname in ('fn_hire_employee','fn_provision_employee','fn_create_employee_record','fn_link_employee_login')
order by p.proname, identity_arguments;

-- B. Does the dropped relation / column really not exist?
select to_regclass('admin.app_user') is null as admin_app_user_absent,
       not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'app_user_id') as app_user_id_absent;

-- C. Database callers of the two routines (any function whose source names them), excluding themselves.
select p.oid::regprocedure as caller, md5(pg_get_functiondef(p.oid)) as caller_md5,
       p.prosrc ilike '%fn_hire_employee%' as calls_hire, p.prosrc ilike '%fn_provision_employee%' as calls_provision
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname in ('wfo','admin','mfin','public')
  and (p.prosrc ilike '%fn_hire_employee%' or p.prosrc ilike '%fn_provision_employee%')
  and p.proname not in ('fn_hire_employee','fn_provision_employee')
order by 1;

-- D. Who may execute them.
select p.oid::regprocedure as routine, coalesce(nullif(a.grantee::regrole::text, '-'), 'PUBLIC') as grantee, a.privilege_type
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
where n.nspname = 'wfo' and p.proname in ('fn_hire_employee','fn_provision_employee')
order by 1, 2;

-- E. The membership shape the replacement would check ("an active membership in this organization").
select table_schema, table_name, column_name, data_type, is_nullable
from information_schema.columns
where table_schema = 'admin' and table_name in ('user_organization','user_role','organization_user','user_membership')
  and column_name in ('auth_user_id','organization_id','status','is_active','user_id')
order by table_schema, table_name, column_name;

-- F. Employees already linked to each Auth user per organization (the uniqueness the replacement relies on).
select indexrelid::regclass as index_name, pg_get_indexdef(indexrelid) as definition
from pg_index where indrelid = 'wfo.wfo_employee'::regclass and pg_get_indexdef(indexrelid) ilike '%auth_user_id%';
