-- READ ONLY live catalog export for WFO leave, timesheets, payroll and employee adoption.
-- Run in Supabase SQL Editor and save the single JSON result as discovery-all.csv.
-- This query does not depend on repository migrations and performs no writes.
with candidate_tables as (
  select c.oid, n.nspname, c.relname, c.relkind, c.relrowsecurity, c.relforcerowsecurity
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname in ('wfo','admin') and c.relkind in ('r','p','v','m')
    and (c.relname ilike '%timesheet%' or c.relname ilike '%leave%'
      or c.relname ilike '%holiday%' or c.relname ilike '%payroll%'
      or c.relname ilike '%payslip%' or c.relname = 'organization'
      or (n.nspname = 'wfo' and c.relname ilike '%employee%'))
), candidate_functions as (
  select p.oid, n.nspname, p.proname
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('wfo','admin') and p.prokind in ('f','p','w') and
    (p.proname ilike '%timesheet%' or p.proname ilike '%leave%'
     or p.proname ilike '%holiday%' or p.proname ilike '%payroll%'
     or p.proname ilike '%payslip%' or p.proname in
       ('fn_caller_organization_id','fn_session_must_change_password','fn_current_employee_id'))
)
select jsonb_build_object(
  'tables', coalesce((select jsonb_agg(jsonb_build_object(
    'schema', nspname, 'name', relname, 'relkind', relkind,
    'rls_enabled', relrowsecurity, 'rls_forced', relforcerowsecurity
  ) order by nspname, relname) from candidate_tables), '[]'::jsonb),
  'columns', coalesce((select jsonb_agg(jsonb_build_object(
    'schema', c.table_schema, 'table', c.table_name, 'ordinal_position', c.ordinal_position,
    'name', c.column_name, 'data_type', c.data_type, 'udt_name', c.udt_name,
    'nullable', c.is_nullable, 'default', c.column_default,
    'numeric_precision', c.numeric_precision, 'numeric_scale', c.numeric_scale
  ) order by c.table_schema, c.table_name, c.ordinal_position)
    from information_schema.columns c join candidate_tables t
      on t.nspname = c.table_schema and t.relname = c.table_name), '[]'::jsonb),
  'constraints', coalesce((select jsonb_agg(jsonb_build_object(
    'schema', n.nspname, 'table', t.relname, 'name', con.conname, 'type', con.contype,
    'validated', con.convalidated, 'definition', pg_get_constraintdef(con.oid, true)
  ) order by n.nspname, t.relname, con.conname)
    from pg_constraint con join pg_class t on t.oid = con.conrelid
    join pg_namespace n on n.oid = t.relnamespace join candidate_tables ct on ct.oid = t.oid), '[]'::jsonb),
  'triggers', coalesce((select jsonb_agg(jsonb_build_object(
    'table_schema', tn.nspname, 'table', t.relname, 'trigger', tr.tgname,
    'trigger_definition', pg_get_triggerdef(tr.oid, true), 'function_schema', pn.nspname,
    'function', p.proname, 'function_md5', md5(pg_get_functiondef(p.oid)),
    'function_definition', pg_get_functiondef(p.oid)
  ) order by tn.nspname, t.relname, tr.tgname)
    from pg_trigger tr join pg_class t on t.oid = tr.tgrelid
    join pg_namespace tn on tn.oid = t.relnamespace join candidate_tables ct on ct.oid = t.oid
    join pg_proc p on p.oid = tr.tgfoid join pg_namespace pn on pn.oid = p.pronamespace
    where not tr.tgisinternal), '[]'::jsonb),
  'policies', coalesce((select jsonb_agg(jsonb_build_object(
    'schema', schemaname, 'table', tablename, 'name', policyname,
    'permissive', permissive, 'roles', roles, 'command', cmd, 'using', qual, 'check', with_check
  ) order by schemaname, tablename, policyname)
    from pg_policies where schemaname in ('wfo','admin') and
      tablename ilike any(array['%timesheet%','%leave%','%holiday%','%payroll%','%payslip%'])), '[]'::jsonb),
  'grants', coalesce((
    select jsonb_agg(x.item order by x.sort_key)
    from (
      select format('table:%s.%s:%s:%s:%s', table_schema, table_name, grantee, privilege_type, is_grantable) as sort_key,
        jsonb_build_object('kind','table','schema',table_schema,'object',table_name,'grantee',grantee,
          'privilege',privilege_type,'grantable',is_grantable) as item
      from information_schema.table_privileges
      where table_schema in ('wfo','admin') and table_name in (select relname from candidate_tables)
      union all
      select format('function:%s.%s:%s:%s', n.nspname, p.proname, coalesce(r.rolname,'PUBLIC'), a.privilege_type),
        jsonb_build_object('kind','function','schema',n.nspname,
          'object',p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
          'grantee',coalesce(r.rolname,'PUBLIC'),'privilege',a.privilege_type,'grantable',a.is_grantable)
      from candidate_functions cf join pg_proc p on p.oid = cf.oid
      join pg_namespace n on n.oid = p.pronamespace
      cross join lateral aclexplode(coalesce(p.proacl, acldefault('f',p.proowner))) a
      left join pg_roles r on r.oid = a.grantee
    ) x
  ), '[]'::jsonb),
  'functions', coalesce((select jsonb_agg(jsonb_build_object(
    'schema', cf.nspname, 'name', cf.proname, 'identity_arguments', pg_get_function_identity_arguments(p.oid),
    'result', pg_get_function_result(p.oid), 'security_definer', p.prosecdef,
    'settings', p.proconfig, 'md5', md5(pg_get_functiondef(p.oid)),
    'definition', pg_get_functiondef(p.oid)
  ) order by cf.nspname, cf.proname, pg_get_function_identity_arguments(p.oid))
    from candidate_functions cf join pg_proc p on p.oid = cf.oid), '[]'::jsonb),
  'interfaces', coalesce((select jsonb_agg(jsonb_build_object(
    'interface_id', interface_id, 'interface_code', interface_code, 'interface_name', interface_name,
    'route', route, 'component_key', component_key, 'status', status, 'display_order', display_order,
    'module_id', module_id, 'application_id', application_id
  ) order by application_id, module_id, display_order, interface_code)
    from admin.application_interface where interface_code ilike any(array[
      '%TIMESHEET%','%LEAVE%','%HOLIDAY%','%PAYSLIP%','%PAYROLL%'])
      or route ilike any(array['%timesheet%','%leave%','%holiday%','%payslip%','%payroll%'])), '[]'::jsonb),
  'organization_time_zone_columns', coalesce((select jsonb_agg(jsonb_build_object(
    'schema', table_schema, 'table', table_name, 'column', column_name,
    'data_type', data_type, 'nullable', is_nullable
  ) order by table_schema, table_name, ordinal_position)
    from information_schema.columns where table_schema = 'admin' and table_name = 'organization'
      and (column_name ilike '%timezone%' or column_name ilike '%time_zone%')), '[]'::jsonb),
  'employee_columns', coalesce((select jsonb_agg(jsonb_build_object(
    'schema', table_schema, 'table', table_name, 'column', column_name,
    'data_type', data_type, 'nullable', is_nullable
  ) order by ordinal_position)
    from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee'), '[]'::jsonb),
  'leave_l2_install', coalesce((select jsonb_agg(to_jsonb(i)) from wfo.wfo_leave_l2_install i), '[]'::jsonb),
  'legacy_app_user_references', coalesce((select jsonb_agg(jsonb_build_object(
    'schema', n.nspname, 'name', p.proname,
    'identity_arguments', pg_get_function_identity_arguments(p.oid),
    'md5', md5(pg_get_functiondef(p.oid)), 'definition', pg_get_functiondef(p.oid)
  ) order by n.nspname, p.proname, pg_get_function_identity_arguments(p.oid))
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname not in ('pg_catalog','information_schema') and p.prokind in ('f','p','w')
      and pg_get_functiondef(p.oid) ilike '%app_user%'), '[]'::jsonb)
) as discovery;
