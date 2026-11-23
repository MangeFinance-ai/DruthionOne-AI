-- Workforce rows are visible and writable ONLY in the caller's ACTIVE organization, decided by the database.
--
-- DEPENDS ON 20260930230000 (admin.fn_caller_organization_id). NOT APPLIED to any database. Do not apply until Backend Phase 1 has been
-- rehearsed on a scratch copy; this file is part of that rehearsal, after 280000.
-- ROLLBACK: supabase/rollbacks/20260930290000_wfo_active_organization_rls_rollback.sql
--
-- ============================================================================================
-- WHY THIS EXISTS
-- ============================================================================================
--   Every Workforce policy admits a row when the caller holds the right interface privilege IN THE ROW'S OWN ORGANIZATION
--   (admin.fn_has_interface_privilege_in_org(organization_id, ...)). A person who holds Workforce privileges in Organization A AND in
--   Organization B therefore reads and writes BOTH organizations' rows at once, whichever is "active". The screens filter by the active
--   organization -- and the list page says so in a comment -- but that is the UI hiding data, not the database withholding it: a direct
--   API request for Organization A's employees while Organization B is active succeeds.
--
--   The self-service reads are worse: several match a person's rows by their login alone, so an employee who exists in two organizations
--   sees BOTH profiles' data merged.
--
-- ============================================================================================
-- WHAT THIS FILE DOES
-- ============================================================================================
--   For EVERY row-security-enabled table in schema wfo that has an organization_id column, a RESTRICTIVE policy `active_organization_only`:
--       organization_id IS NULL  OR  organization_id = admin.fn_caller_organization_id()
--   (USING and WITH CHECK, all commands, role authenticated). A restrictive policy is ANDed with the existing permissive ones, so it can
--   only NARROW access: it never admits a row a permissive policy refused, and it does not touch a single existing policy. The
--   `organization_id IS NULL` arm keeps platform-wide reference rows (if any) readable exactly as they were; it cannot admit anything the
--   permissive policies did not.
--
--   admin.fn_caller_organization_id() is server-derived (the caller's user_context, else their primary membership) and returns NULL for a
--   session that must still change its temporary password (280000), so such a session matches no organization's rows at all.
--
--   THE RULE IS THE ACTIVE ORGANIZATION, NOT "ANY ORGANIZATION I BELONG TO". Switching organization (admin.fn_switch_organization) is the
--   one way to see another organization's Workforce data, and it re-validates membership.
--
-- ⚠️ WHAT THIS DOES NOT COVER (recorded, not hidden):
--    * SECURITY DEFINER routines bypass row security by design. The Workforce ones derive the organization from
--      admin.fn_caller_organization_id() themselves and never accept one from the caller; wfo.fn_my_profile and friends (300000) do the same.
--    * Tables with row security DISABLED, and tables with no organization_id column, are not touched (enabling row security or inventing a
--      join predicate here would risk locking everyone out). The suite (foundation_org_scope_290000_test.sql, 10.x) lists them.
--    * admin.* and mfin.* tables are deliberately NOT changed: their policies serve platform administrators and MFIN roles whose scope is
--      defined elsewhere. Only the forced-password-change guard (280000) is applied to them.
--    * A platform administrator now sees Workforce rows of ONE organization at a time -- the active one. That is the intended reading of
--      "the active organization is authoritative"; if a cross-organization Workforce report is ever needed it needs its own reviewed function.

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
begin
  if to_regprocedure('admin.fn_caller_organization_id()') is null then
    raise exception '20260930290000 requires 20260930230000_auth_uuid_identity_core.sql to be applied first.';
  end if;
  if to_regclass('wfo.wfo_employee') is null then
    raise exception 'wfo.wfo_employee is required.';
  end if;
end $$;

-- ============================================================================================
-- PART A: THE RESTRICTIVE POLICY, on every row-secured wfo table that has an organization_id
-- ============================================================================================
-- `(select ...)` makes the active organization an InitPlan: evaluated once per statement, not once per row.
do $$
declare
  r record;
  v_count integer := 0;
begin
  for r in
    select n.nspname as s, c.relname as t
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'wfo' and c.relkind in ('r', 'p') and c.relrowsecurity
      and exists (select 1 from pg_attribute a where a.attrelid = c.oid and a.attname = 'organization_id' and a.attnum > 0 and not a.attisdropped)
  loop
    execute format('drop policy if exists active_organization_only on %I.%I', r.s, r.t);
    execute format(
      'create policy active_organization_only on %I.%I as restrictive for all to authenticated
         using (organization_id is null or organization_id = (select admin.fn_caller_organization_id()))
         with check (organization_id is null or organization_id = (select admin.fn_caller_organization_id()))', r.s, r.t);
    v_count := v_count + 1;
  end loop;
  raise notice '20260930290000: active_organization_only applied to % wfo tables.', v_count;
  if v_count = 0 then
    raise exception 'No row-security-enabled wfo table with an organization_id was found; nothing was protected.';
  end if;
end $$;

-- ============================================================================================
-- PART B: POST-CONDITIONS
-- ============================================================================================
do $$
declare v_missing text;
begin
  select string_agg(n.nspname || '.' || c.relname, ', ') into v_missing
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'wfo' and c.relkind in ('r', 'p') and c.relrowsecurity
    and exists (select 1 from pg_attribute a where a.attrelid = c.oid and a.attname = 'organization_id' and a.attnum > 0 and not a.attisdropped)
    and not exists (select 1 from pg_policies p where p.schemaname = n.nspname and p.tablename = c.relname
                    and p.policyname = 'active_organization_only' and p.permissive = 'RESTRICTIVE');
  if v_missing is not null then
    raise exception 'Post-condition failed: no active_organization_only policy on %.', v_missing;
  end if;
end $$;

commit;
