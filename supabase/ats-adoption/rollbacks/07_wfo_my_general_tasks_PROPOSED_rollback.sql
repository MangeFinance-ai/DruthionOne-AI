-- ROLLBACK for 07_wfo_my_general_tasks_PROPOSED.sql. Drops wfo.fn_my_general_tasks(). It does
-- not touch wfo_task, wfo_employee, or any interface row -- the forward file never wrote to
-- those, so there is nothing to undo there.

begin;

do $preflight$
begin
  if to_regprocedure('wfo.fn_my_general_tasks()') is null then
    raise exception '07_wfo_my_general_tasks_PROPOSED.sql does not appear to be applied. Nothing was changed.';
  end if;
end $preflight$;

DROP FUNCTION IF EXISTS wfo.fn_my_general_tasks();

do $postcheck$
begin
  if to_regprocedure('wfo.fn_my_general_tasks()') is not null then
    raise exception 'Postcondition failed: wfo.fn_my_general_tasks() still exists.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261018120000';

commit;
