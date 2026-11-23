-- Druthion One -- 20260930358000, converted to an explicit, documented NO-OP.
--
-- ⚠️ THIS FILE NEVER ACTUALLY APPLIED TO ftvphmlllttgtpmmgzvp. Confirmed live by reading
-- admin.fn_can_view_role_row and admin.fn_role_directory() directly off pg_proc: both still carry
-- their pre-358000 bodies (the organization_role-gated fn_can_view_role_row, and the 13-output-
-- column 20260930355000 fn_role_directory), even though 20260930357000 -- a later migration in
-- this same file range -- IS live. Reproduced why, directly against this database, in a
-- transaction rolled back immediately after:
--
--   CREATE OR REPLACE FUNCTION admin.fn_role_directory() RETURNS TABLE(..., can_view boolean, ...)
--   => ERROR 42P13: cannot change return type of existing function
--      DETAIL:  Row type defined by OUT parameters is different.
--      HINT:  Use DROP FUNCTION admin.fn_role_directory() first.
--
-- This file's original Part 2 inserted can_view/can_assign/can_delete/unavailable_reason BEFORE the
-- existing trailing is_root_context column instead of appending them -- CREATE OR REPLACE FUNCTION
-- does not permit that for a table-returning function without DROP FUNCTION first. Because the
-- whole file was one begin/commit block, that DDL error aborted the entire transaction, Part 1's
-- fn_can_view_role_row fix included. pglast (the only syntax-check tool available here) cannot
-- catch this class of defect -- the statement is syntactically valid SQL; it only fails against a
-- live catalog carrying a differently-shaped existing function.
--
-- 20260930360000_role_org_assignable_visibility_gate.sql SUPERSEDES this file entirely: it performs
-- the correct DROP FUNCTION + CREATE FUNCTION for admin.fn_role_directory(), applies the equivalent
-- (and corrected -- org_assignable- and provisioning-aware) fix to admin.fn_can_view_role_row, and
-- closes a second, independent gap this file never addressed (admin.role.org_assignable was never
-- read by any version of either function). Full root-cause and fix detail:
-- docs/ROLE-PUBLICATION-AUDIT-360000.md.
--
-- WHY THIS FILE IS KEPT, NOT DELETED: an already-numbered migration is never removed from history
-- (see CLAUDE.md rule 6, "forward-only"). Since it never actually took effect, rewriting its body
-- into an explicit, harmless no-op is the smallest correct fix -- not "rewriting an already-applied
-- migration" (it was never applied), and not leaving an invalid, always-failing 42P13 statement
-- sitting in the migration chain for the next person (or automation) to hit.
--
-- Applying this file, at any point, before or after 20260930360000, changes nothing and always
-- succeeds.
--
-- Reversible: supabase/rollbacks/20260930358000_role_visibility_assignability_separation_rollback.sql
-- (also a no-op, for the identical reason).

begin;

do $noop$
begin
  raise notice '20260930358000 is a documented no-op, superseded by 20260930360000_role_org_assignable_visibility_gate.sql. See this file''s own header for the confirmed-live root cause (PostgreSQL 42P13) and docs/ROLE-PUBLICATION-AUDIT-360000.md for the full story. Nothing was changed by this migration.';
end $noop$;

commit;
