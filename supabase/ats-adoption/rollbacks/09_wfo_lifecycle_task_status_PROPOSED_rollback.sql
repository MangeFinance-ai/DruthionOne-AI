-- Rollback for 09_wfo_lifecycle_task_status_PROPOSED.sql. Removes only the new status-transition
-- function and its manually-recorded ledger row. Task status changes already made through the
-- function are business records and are deliberately not rewritten.

begin;

do $preflight$
declare
  v_definition text;
begin
  if to_regprocedure('wfo.fn_set_lifecycle_task_status(uuid,text)') is null then
    raise exception 'fn_set_lifecycle_task_status is absent; 09 does not appear to be applied. Nothing was changed.';
  end if;
  v_definition := pg_get_functiondef('wfo.fn_set_lifecycle_task_status(uuid,text)'::regprocedure);
  if v_definition not ilike '%Only open and in_progress are board-editable lifecycle states.%'
     or v_definition not ilike '%WFO_HR_ONBOARDING%'
     or v_definition not ilike '%WFO_HR_OFFBOARDING%' then
    raise exception 'fn_set_lifecycle_task_status has drifted since 09; refusing to drop it.';
  end if;
end $preflight$;

drop function wfo.fn_set_lifecycle_task_status(uuid, text);

delete from supabase_migrations.schema_migrations
where version = '20261018150000' and name = 'wfo_lifecycle_task_status';

notify pgrst, 'reload schema';

commit;

