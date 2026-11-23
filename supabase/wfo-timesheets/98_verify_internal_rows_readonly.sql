-- Read-only verification for the INTERNAL row fix. Returns schema, FK, helper and trigger evidence.
select c.table_schema, c.table_name, c.column_name, c.is_nullable, c.data_type
from information_schema.columns c
where c.table_schema = 'wfo' and c.table_name = 'wfo_timesheet_entry'
  and c.column_name = 'project_id';

select con.conname, con.convalidated, pg_get_constraintdef(con.oid, true) as definition
from pg_constraint con
where con.conrelid = to_regclass('wfo.wfo_timesheet_entry')
  and con.conname = 'wfo_timesheet_entry_project_fkey';

select tr.tgname, tr.tgenabled, pg_get_triggerdef(tr.oid, true) as definition,
       md5(pg_get_functiondef(p.oid)) as function_md5,
       pg_get_functiondef(p.oid) as function_definition
from pg_trigger tr join pg_proc p on p.oid = tr.tgfoid
where tr.tgrelid = to_regclass('wfo.wfo_timesheet_entry')
  and tr.tgname in ('trg_wfo_timesheet_entry_guard','trg_wfo_timesheet_entry_total')
order by tr.tgname;

select p.oid::regprocedure as function_signature,
       md5(pg_get_functiondef(p.oid)) as function_md5,
       pg_get_functiondef(p.oid) as function_definition
from pg_proc p
where p.oid = to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)');

select count(*) filter (where project_id is null) as internal_entry_rows,
       count(*) filter (where project_id is not null) as project_entry_rows
from wfo.wfo_timesheet_entry;
