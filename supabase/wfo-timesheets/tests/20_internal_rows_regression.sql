-- SQL behavior regression for project-less INTERNAL rows.
-- Run in the disposable local fixture after applying the proposed row-kind migration.
-- NOT RUN: this checkout has no local PostgreSQL server configured.
\set ON_ERROR_STOP on
begin;
select set_config('test.uid', '00000000-0000-0000-0000-000000000001', true);
select set_config('test.org', '1', true);

do $precheck$
begin
  if (select a.attnotnull from pg_attribute a where a.attrelid = 'wfo.wfo_timesheet_entry'::regclass
      and a.attname = 'project_id' and a.attnum > 0 and not a.attisdropped) then
    raise exception 'FAIL internal-row regression requires nullable project_id';
  end if;
end
$precheck$;

-- Blank summary is rejected with the specific server message, including on an INTERNAL row.
do $blank_summary$
begin
  begin
    perform wfo.fn_save_my_timesheet('2026-10-12',
      '[{"project_id":null,"row_kind":"internal","work_date":"2026-10-12","hours":8,"description":null,"is_billable":false}]'::jsonb, null);
    raise exception 'FAIL blank internal summary unexpectedly saved';
  exception when check_violation then
    if sqlerrm <> 'Work summary required.' then raise; end if;
  end;
end
$blank_summary$;

-- Exact reported week, now with the summary required by the live row guard.
select wfo.fn_save_my_timesheet('2026-10-12',
  '[{"project_id":null,"row_kind":"internal","work_date":"2026-10-12","hours":8,"description":"Internal administration","is_billable":false},
    {"project_id":null,"row_kind":"internal","work_date":"2026-10-13","hours":8,"description":"Internal administration","is_billable":false},
    {"project_id":null,"row_kind":"internal","work_date":"2026-10-14","hours":8,"description":"Internal administration","is_billable":false},
    {"project_id":null,"row_kind":"internal","work_date":"2026-10-15","hours":8,"description":"Internal administration","is_billable":false},
    {"project_id":null,"row_kind":"internal","work_date":"2026-10-16","hours":8,"description":"Internal administration","is_billable":false}]'::jsonb, null);

do $assert$
begin
  if (select total_hours from wfo.wfo_timesheet where employee_id = wfo.fn_current_employee_id() and week_start = '2026-10-12') <> 40 then
    raise exception 'FAIL exact INTERNAL-only week total is not 40.00';
  end if;
  if (select count(*) from wfo.wfo_timesheet_entry e join wfo.wfo_timesheet t using (timesheet_id)
      where t.employee_id = wfo.fn_current_employee_id() and t.week_start = '2026-10-12' and e.project_id is null) <> 5 then
    raise exception 'FAIL expected five saved project-less day entries';
  end if;
end
$assert$;

-- Mix a real project and INTERNAL day rows; then edit/re-save the complete week.
select wfo.fn_save_my_timesheet('2026-10-12',
  '[{"project_id":"00000000-0000-0000-0000-0000000000a1","row_kind":"project","work_date":"2026-10-12","hours":2,"description":"Project work"},
    {"project_id":null,"row_kind":"internal","work_date":"2026-10-13","hours":3,"description":"Internal administration","is_billable":false}]'::jsonb, null);
select wfo.fn_save_my_timesheet('2026-10-12',
  '[{"project_id":"00000000-0000-0000-0000-0000000000a1","row_kind":"project","work_date":"2026-10-12","hours":4,"description":"Edited project work"},
    {"project_id":null,"row_kind":"internal","work_date":"2026-10-13","hours":5,"description":"Internal administration","is_billable":false}]'::jsonb, null);

-- A failed replacement is statement-atomic: old saved rows and total remain after the bad save.
do $failed_save$
begin
  begin
    perform wfo.fn_save_my_timesheet('2026-10-12',
      '[{"project_id":"00000000-0000-0000-0000-0000000000a2","row_kind":"project","work_date":"2026-10-12","hours":1,"description":"Bad project"}]'::jsonb, null);
    raise exception 'FAIL invalid project save unexpectedly succeeded';
  exception when others then
    if sqlerrm like 'FAIL invalid project save%' then raise; end if;
  end;
  if (select total_hours from wfo.wfo_timesheet where employee_id = wfo.fn_current_employee_id() and week_start = '2026-10-12') <> 9 then
    raise exception 'FAIL earlier saved total changed after failed save';
  end if;
  if (select count(*) from wfo.wfo_timesheet_entry e join wfo.wfo_timesheet t using (timesheet_id)
      where t.employee_id = wfo.fn_current_employee_id() and t.week_start = '2026-10-12') <> 2 then
    raise exception 'FAIL earlier saved rows changed after failed save';
  end if;
end
$failed_save$;

rollback;
