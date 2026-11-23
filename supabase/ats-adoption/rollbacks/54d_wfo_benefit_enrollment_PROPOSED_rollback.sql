-- ROLLBACK for file 54d (ledger 20261112233000). PROPOSED, NOT APPLIED.
-- Drops the two functions and the table. REFUSES to run (changing nothing) while any enrollment row exists: the rows are history and are not deleted silently.
-- Run it BEFORE rolling back file 54a.

begin;

do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112233000') then
    raise exception 'BEN_ROLLBACK_DRIFT: ledger row 20261112233000 is not there; file 54d is not applied. Nothing was changed.';
  end if;
  if exists (select 1 from wfo.wfo_benefit_enrollment) then
    raise exception 'BEN_ROLLBACK_DATA: enrollment rows exist. Export them first; they are history and are not deleted by a rollback. Nothing was changed.';
  end if;
end $preflight$;

drop function wfo.fn_benefit_enrollments_list(uuid, boolean);
drop function wfo.fn_benefit_enrollment_save(uuid, uuid, jsonb);
drop table wfo.wfo_benefit_enrollment;
drop function wfo.fn_wfo_benefit_enrollment_immutable();

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112233000';

commit;
