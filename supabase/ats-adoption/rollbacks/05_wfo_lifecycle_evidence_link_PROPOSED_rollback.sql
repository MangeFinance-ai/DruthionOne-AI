-- ROLLBACK for 05_wfo_lifecycle_evidence_link_PROPOSED.sql.
-- Drops wfo.fn_link_lifecycle_evidence. Does NOT delete any wfo_lifecycle_task_evidence rows
-- written while the function was live -- those are real evidence links and stay; the only effect
-- is that no NEW link can be made through this function until it is re-applied.

begin;

do $preflight$
begin
  if to_regprocedure('wfo.fn_link_lifecycle_evidence(uuid,uuid)') is null then
    raise exception '05_wfo_lifecycle_evidence_link_PROPOSED.sql does not appear to be applied. Nothing was changed.';
  end if;
end $preflight$;

DROP FUNCTION IF EXISTS wfo.fn_link_lifecycle_evidence(uuid, uuid);

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261018100000';

commit;
