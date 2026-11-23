-- Rollback for 20261013180000_mfin_active_organization_rls.sql.
--
-- WHAT THIS REVERSES: every `mfin_active_organization_only` policy, on both the `mfin` tables (Part A, discovered by name at rollback
-- time rather than re-enumerated, so it also removes any the forward migration's loop found that this comment does not name) and the
-- two named `admin` tables (Part C). The migration changed no function and no other policy, so this is the whole rollback.
--
-- IRREVERSIBLE / NOT REVERSED -- read before relying on this file:
--   L1. AFTER THIS ROLLBACK a user privileged in more than one organization can again read and write ALL of them through mfin's direct
--       PostgREST tables at once, whichever organization is active, exactly as before 20261013180000 — including
--       admin.organization_location and admin.code_value.
--   L2. This file is independent of 20260930290000_wfo_active_organization_rls_rollback.sql — it filters by policy name
--       `mfin_active_organization_only`, never the bare `active_organization_only` WFO's rollback checks, so running one does not
--       disturb the other regardless of order.
--
-- Safe to run when the migration was never applied: every DROP is IF EXISTS.

begin;

do $$
declare r record;
begin
  for r in select schemaname as s, tablename as t from pg_policies where policyname = 'mfin_active_organization_only' and schemaname in ('mfin', 'admin') loop
    execute format('drop policy if exists mfin_active_organization_only on %I.%I', r.s, r.t);
  end loop;
  if exists (select 1 from pg_policies where policyname = 'mfin_active_organization_only') then
    raise exception 'Post-condition failed: a mfin_active_organization_only policy survived the rollback.';
  end if;
end $$;

commit;
