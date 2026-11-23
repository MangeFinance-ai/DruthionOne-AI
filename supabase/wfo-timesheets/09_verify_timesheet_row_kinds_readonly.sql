-- READ ONLY. Confirm row-kind shape, constraints, unique indexes, guarded function sources, the
-- future-date helpers, and grants. Run after 20261022140000; every statement is a SELECT.
select table_schema, table_name, column_name, data_type, is_nullable, column_default
from information_schema.columns
where table_schema='wfo' and table_name='wfo_timesheet_entry' and column_name in ('project_id','row_kind','description')
order by ordinal_position;

select conname, contype, convalidated, pg_get_constraintdef(oid, true) as definition
from pg_constraint where conrelid='wfo.wfo_timesheet_entry'::regclass order by conname;

select indexname, indexdef from pg_indexes
where schemaname='wfo' and tablename='wfo_timesheet_entry' order by indexname;

select p.oid::regprocedure as signature, md5(pg_get_functiondef(p.oid)) as live_md5,
       pg_get_functiondef(p.oid) as source
from pg_proc p join pg_namespace n on n.oid=p.pronamespace
where n.nspname='wfo' and p.oid in (
  to_regprocedure('wfo.fn_save_my_timesheet(date,jsonb,text)'),
  to_regprocedure('wfo.fn_my_timesheet(date)'),
  to_regprocedure('wfo.fn_submit_my_timesheet(date)'),
  to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb)'),
  to_regprocedure('wfo.fn_wfo_timesheet_entry_guard()'),
  to_regprocedure('wfo.fn_timesheet_local_date(bigint,timestamp with time zone)'),
  to_regprocedure('wfo.fn_timesheet_submit_from(date)')
)
order by p.oid::regprocedure::text;

-- Grants: the three self-service functions for authenticated only; the helpers and the trigger
-- function for nobody outside the owner.
select s.sig,
       has_function_privilege('authenticated', to_regprocedure(s.sig), 'EXECUTE') as authenticated_execute,
       has_function_privilege('anon', to_regprocedure(s.sig), 'EXECUTE')          as anon_execute,
       exists (select 1 from pg_proc p, aclexplode(p.proacl) a where p.oid = to_regprocedure(s.sig) and a.grantee = 0) as public_execute
from (values ('wfo.fn_my_timesheet(date)'), ('wfo.fn_save_my_timesheet(date,jsonb,text)'), ('wfo.fn_submit_my_timesheet(date)'),
             ('wfo.fn_replace_timesheet_entries(uuid,jsonb)'), ('wfo.fn_wfo_timesheet_entry_guard()'),
             ('wfo.fn_timesheet_local_date(bigint,timestamp with time zone)'), ('wfo.fn_timesheet_submit_from(date)')) s(sig)
where to_regprocedure(s.sig) is not null;

-- Each organization's "today" as the future-date rule sees it, beside its stored time zone.
select o.organization_id, o.time_zone, wfo.fn_timesheet_local_date(o.organization_id, now()) as organization_today
from admin.organization o
where to_regprocedure('wfo.fn_timesheet_local_date(bigint,timestamp with time zone)') is not null
order by o.organization_id;
