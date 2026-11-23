-- Rollback for 20260930290000_wfo_active_organization_rls.sql.
--
-- WHAT THIS REVERSES: every `active_organization_only` policy on the wfo schema. The migration changed no function and no other policy, so
-- this is the whole rollback.
--
-- IRREVERSIBLE / NOT REVERSED -- read before relying on this file:
--   L1. AFTER THIS ROLLBACK a person who holds Workforce privileges in more than one organization can again read and write ALL of them at once,
--       whichever is active -- and the self-service reads that match by login alone can again merge two organizations' profiles.
--   L2. ORDER: roll back 300000 first (its tests and screens assume this scope), and 280000 AFTER this file (280000 owns
--       admin.fn_caller_organization_id's guard; this file only removes policies that call it).
--
-- Safe to run when the migration was never applied: every DROP is IF EXISTS.

begin;

do $$
declare r record;
begin
  for r in select schemaname as s, tablename as t from pg_policies where policyname = 'active_organization_only' and schemaname = 'wfo' loop
    execute format('drop policy if exists active_organization_only on %I.%I', r.s, r.t);
  end loop;
  if exists (select 1 from pg_policies where policyname = 'active_organization_only') then
    raise exception 'Post-condition failed: an active_organization_only policy survived the rollback.';
  end if;
end $$;

commit;
