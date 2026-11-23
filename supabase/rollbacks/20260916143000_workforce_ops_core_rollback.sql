-- Rollback is intentionally protective: no operational rows are deleted.
begin;
do $$ begin
  if exists (select 1 from wfo.wfo_person) or exists (select 1 from wfo.wfo_project) or exists (select 1 from wfo.wfo_timesheet) or exists (select 1 from wfo.wfo_leave_request) or exists (select 1 from wfo.wfo_task) then
    raise exception 'Workforce Ops contains records; refusing destructive rollback.';
  end if;
end $$;
drop table if exists wfo.wfo_task;
drop table if exists wfo.wfo_leave_request;
drop table if exists wfo.wfo_timesheet;
drop table if exists wfo.wfo_project;
drop table if exists wfo.wfo_person;
commit;
