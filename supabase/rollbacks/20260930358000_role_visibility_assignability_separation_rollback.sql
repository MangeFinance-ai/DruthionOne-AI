-- Rollback for 20260930358000_role_visibility_assignability_separation.sql.
--
-- The forward migration is a documented no-op (it never actually applied to this database as
-- originally written -- see its own header for the confirmed-live 42P13 root cause, and
-- 20260930360000 for the real fix). A no-op has nothing to undo; this rollback is a no-op too.
--
-- Safe to run at any point, applied or not.

begin;

do $noop$
begin
  raise notice '20260930358000 rollback: no-op -- the forward migration never changed anything (see its own header). Nothing was changed by this rollback.';
end $noop$;

commit;
