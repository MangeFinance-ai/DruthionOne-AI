-- Druthion One -- settlement direct-write lockdown.
--
-- ============================================================================
-- WHAT THIS DOES
-- ============================================================================
-- Revokes direct INSERT and UPDATE from `authenticated` on the four settlement
-- tables:
--
--     payment            payment_allocation
--     receipt            receipt_allocation
--
-- Nothing else. No table, no column, no policy, no function, no RPC.
--
-- ============================================================================
-- ⚠️ WHY THIS SHIPS ALONE, AHEAD OF THE ALLOCATION RPCs
-- ============================================================================
-- Stage 2A gave these four tables 24 policies and revoked DELETE. It left the
-- INSERT and UPDATE grants in place, because Stage 2A was about WHO SEES WHOSE
-- ROWS and nothing else. Stage 2B then locked the four INVOICE tables, and only
-- those -- its apply prints `8 direct INSERT/UPDATE grant(s) removed`, which is
-- four tables times two privileges.
--
-- So until this file runs, a signed-in user holding `MFIN_MI_RECEIPT` CREATE in
-- their own organization can POST a `receipt_allocation` row directly. Stage 2A's
-- INSERT policy PERMITS it -- the row is in their own tenant, so the policy is
-- satisfied. Nothing recomputes the invoice afterwards, so `paid_txn_amount`
-- stays 0 and `outstanding_txn_amount` stays at the full total while an
-- allocation row says otherwise. No error is raised at any point.
--
-- ⚠️ THE HARNESS PROVES THIS RATHER THAN ASSERTING IT. Before applying this
--    file it performs exactly that insert, as an ordinary authenticated user,
--    and the insert SUCCEEDS. That counterfactual is the justification for this
--    migration existing; without it, this file is a precaution nobody measured.
--
-- ⚠️ THIS IS AN INTEGRITY LOCKDOWN, NOT A TENANT-ISOLATION FIX. Stage 2A's RLS
--    still confines every direct write to the caller's own organization. Nobody
--    can reach another tenant's rows. What they can do is write their own
--    tenant's financial records in shapes the server contract forbids. Stating
--    the scope accurately matters: overstating it would make the next reader
--    distrust the rest of the file.
--
-- ============================================================================
-- ⚠️ WHAT THIS FILE WILL NOT DO
-- ============================================================================
--   · It does not touch SELECT. Reads stay RLS-gated exactly as Stage 2A left
--     them -- a lockdown that also broke reads would take the product down.
--   · It does not touch the four INVOICE tables. Stage 2B owns those.
--   · It does not touch `service_role`. The backend keeps working; emergency
--     data fixes through the SQL Editor keep working.
--   · It does not remove or add a policy. Stage 2A's 24 stay exactly as they
--     are, and remain the backstop for the day a grant is restored.
--   · It creates NO allocation RPC. There is deliberately no write path after
--     this: §"AFTER THIS MIGRATION" below says what that means.
--   · It does not revoke DELETE -- see the preflight, which refuses instead.
--
-- ============================================================================
-- AFTER THIS MIGRATION: THE FOUR TABLES HAVE NO CLIENT WRITE PATH AT ALL
-- ============================================================================
-- That is intentional and it costs nothing today, because nothing in the
-- product writes them: no RPC, no gateway, no service, no form. Every
-- "Record payment" action in the UI lands in an in-memory prototype array.
-- Verified across the whole `src/` tree -- zero references to these four table
-- names, and none of the ten `.rpc()` calls is a finance function.
--
-- Stage 2C supplies the write path. Until then the correct state for a
-- financial table nothing may legitimately write is: unwritable.
--
-- Schema: app_audit. Idempotent. Reversible.
-- Rollback: rollbacks/20260915090000_mfin_settlement_write_lockdown_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- PREFLIGHT. Refuse rather than proceed on anything unexpected.
-- ============================================================================
do $$
declare
  v_missing text;
  v_public  text;
  v_delete  text;
  v_policies int;
begin
  -- 1a. The four tables exist.
  select string_agg(t, ', ' order by t) into v_missing
  from unnest(array['payment','payment_allocation','receipt','receipt_allocation']) as t
  where to_regclass('app_audit.' || quote_ident(t)) is null;

  if v_missing is not null then
    raise exception 'Settlement table(s) missing from app_audit: %. Nothing was changed.', v_missing;
  end if;

  -- 1b. ⚠️ DIRECT vs PUBLIC. THE DISTINCTION THIS MIGRATION TURNS ON.
  --
  --     A privilege held through a grant to PUBLIC is inherited by every role,
  --     `authenticated` included. `revoke ... from authenticated` does NOT
  --     remove it -- measured during the Stage 2B ACL work, where an
  --     `alter default privileges ... revoke ... from public` turned out to be
  --     a silent no-op, confirmed four ways.
  --
  --     So a PUBLIC grant here would make this entire migration appear to
  --     succeed while changing nothing at all: the closing assertions would
  --     look for a DIRECT grant, find none, and report a clean lockdown over a
  --     table that is still wide open.
  --
  --     Revoking from PUBLIC instead would change access for every role in the
  --     database, which is not what this migration was authorized to do. So it
  --     REFUSES and names the table. The fix is a decision, not a retry.
  select string_agg(distinct cl.relname || '.' || a.privilege_type, ', ')
    into v_public
  from pg_class cl
  join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a
  where n.nspname = 'app_audit'
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')
    and a.grantee = 0                                  -- 0 is PUBLIC
    and a.privilege_type in ('INSERT','UPDATE');

  if v_public is not null then
    raise exception
      'PUBLIC holds % on the settlement tables. Revoking from `authenticated` would not remove it, so this '
      'migration would report success while changing nothing. Revoking from PUBLIC affects every role in the '
      'database and is not what this file was authorized to do. Decide deliberately. Nothing was changed.',
      v_public;
  end if;

  -- 1c. ⚠️ DELETE must already be gone, and this file does not remove it.
  --
  --     Stage 2A revoked DELETE from all eight transaction tables. If it is
  --     held again, Stage 2A's lockdown has been undone -- and if THAT is true,
  --     its 24 policies may be gone too, which is a far larger problem than the
  --     one this file addresses. Closing INSERT/UPDATE while that is true would
  --     paper over it and make the database look locked down.
  --
  --     So: refuse, and say what to check. Handling DELETE is a separate
  --     decision and belongs in its own migration.
  select string_agg(cl.relname, ', ' order by cl.relname) into v_delete
  from pg_class cl
  join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a
  left join pg_roles g on g.oid = a.grantee
  where n.nspname = 'app_audit'
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')
    and coalesce(g.rolname, 'PUBLIC') in ('authenticated', 'PUBLIC')
    and a.privilege_type = 'DELETE';

  if v_delete is not null then
    raise exception
      'DELETE is held on %, which Stage 2A revoked. Stage 2A''s lockdown appears to have been undone -- check '
      'its 24 policies before anything else, because this file cannot tell whether they survived. Handling '
      'DELETE is a separate decision. Nothing was changed.', v_delete;
  end if;

  -- 1d. Stage 2A's policies are present. This migration relies on them staying
  --     as the backstop, so their absence changes what the lockdown means.
  select count(*) into v_policies
  from pg_policies
  where schemaname = 'app_audit'
    and tablename in ('payment','payment_allocation','receipt','receipt_allocation');

  if v_policies < 12 then
    raise exception
      'Expected 12 Stage 2A policies over the four settlement tables (3 each); found %. The database is not in '
      'the state this migration was written for. Nothing was changed.', v_policies;
  end if;

  raise notice 'Preflight passed: 4 settlement tables present, no PUBLIC INSERT/UPDATE, DELETE already absent, % policies intact.', v_policies;
end $$;

-- ============================================================================
-- PART 1b -- Photograph everything this migration must NOT change.
--
-- ⚠️ THIS IS HOW "STAGE 2B IS UNTOUCHED" GETS PROVED RATHER THAN ASSUMED.
--
--    The obvious spelling -- assert at the end that Stage 2B's four RPCs EXIST
--    -- is wrong twice over. It does not prove this file left them alone (they
--    could have existed all along and still been altered), and it turns Stage
--    2B into a hard PREREQUISITE for a migration that is meant to stand alone.
--    A database rebuilt from scratch, or an environment where Stage 2B has not
--    been applied, would then be refused for no reason.
--
--    So: measure the before state here, compare after. Unchanged is the claim,
--    and unchanged is what gets checked -- whether the count is four or zero.
-- ============================================================================
drop table if exists pg_temp.tmp_lockdown_before;
create temporary table pg_temp.tmp_lockdown_before as
select
  (select count(*) from unnest(array[
      'fn_mfin_create_ar_invoice(jsonb, jsonb)',
      'fn_mfin_create_ap_invoice(jsonb, jsonb)',
      'fn_mfin_update_ar_invoice(uuid, jsonb)',
      'fn_mfin_update_ap_invoice(uuid, jsonb)']) as f
    where to_regprocedure('app_audit.' || f) is not null)      as stage2b_rpcs,
  (select count(*) from pg_class cl
     join pg_namespace n on n.oid = cl.relnamespace
     cross join lateral aclexplode(cl.relacl) a
     join pg_roles g on g.oid = a.grantee
    where n.nspname = 'app_audit'
      and cl.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
      and g.rolname = 'authenticated'
      and a.privilege_type in ('INSERT','UPDATE'))                 as invoice_write_grants,
  (select count(*) from pg_policies
    where schemaname = 'app_audit'
      and tablename in ('payment','payment_allocation','receipt','receipt_allocation')) as settlement_policies;

do $$
declare r record;
begin
  select * into r from pg_temp.tmp_lockdown_before;
  raise notice 'Before: % Stage 2B RPC(s) present, % invoice write grant(s) to authenticated, % settlement policies.',
    r.stage2b_rpcs, r.invoice_write_grants, r.settlement_policies;
  if r.stage2b_rpcs = 0 then
    raise notice 'Stage 2B is not installed on this database. That is fine -- this migration is standalone. It will simply prove it left that state alone.';
  end if;
end $$;

-- ============================================================================
-- PART 2 -- The restore point.
--
-- Shared with Stage 2A and Stage 2B; rows are keyed by migration name. Created
-- here only if an earlier migration has not already made it -- and its shape
-- must match, or the insert below fails loudly rather than silently writing a
-- row the rollback cannot read.
-- ============================================================================
create table if not exists app_audit.acl_restore_point (
  migration      text        not null,
  table_name     text        not null,
  grantee        text        not null,
  privilege      text        not null,
  change         text        not null check (change in ('GRANTED', 'REVOKED')),
  recorded_at    timestamptz not null default now(),
  primary key (migration, table_name, grantee, privilege)
);

comment on table app_audit.acl_restore_point is
  'Privileges a named migration actually changed, and in which direction, so its rollback restores the exact prior ACL. Written by the migration, emptied by its rollback. Shared by every migration that changes grants; rows are keyed by migration name.';

-- ============================================================================
-- PART 3 -- ⚠️ THE LOCKDOWN.
--
-- ⚠️ RECORD ONLY WHAT WAS ACTUALLY HELD. The `if exists` is not defensive
--    padding -- it is what stops the rollback from GRANTING a privilege the
--    database never had. A rollback that widens access is not a rollback, and
--    on a database where one of these grants was already absent, an
--    unconditional record would produce exactly that.
--
-- ⚠️ Read from `relacl` via aclexplode, not `has_table_privilege`. The latter
--    answers true through a PUBLIC grant and cannot tell the two apart -- and
--    the two need different remedies. PART 1 has already refused the PUBLIC
--    case, so anything found here is a genuine direct grant.
-- ============================================================================
do $$
declare
  r record;
  v_priv text;
  v_removed int := 0;
  v_skipped int := 0;
begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    raise notice 'Role `authenticated` does not exist here; nothing to lock down.';
    return;
  end if;

  for r in select t from unnest(array[
      'payment','payment_allocation','receipt','receipt_allocation']) as t
  loop
    foreach v_priv in array array['INSERT', 'UPDATE'] loop
      if exists (
        select 1 from pg_class cl
        join pg_namespace n on n.oid = cl.relnamespace
        cross join lateral aclexplode(cl.relacl) a
        join pg_roles g on g.oid = a.grantee
        where n.nspname = 'app_audit' and cl.relname = r.t
          and g.rolname = 'authenticated' and a.privilege_type = v_priv
      ) then
        insert into app_audit.acl_restore_point
          (migration, table_name, grantee, privilege, change)
        values ('20260915090000_mfin_settlement_write_lockdown', r.t, 'authenticated', v_priv, 'REVOKED')
        on conflict (migration, table_name, grantee, privilege) do nothing;

        execute format('revoke %s on app_audit.%I from authenticated', v_priv, r.t);
        v_removed := v_removed + 1;
      else
        -- Already absent. Not recorded, so the rollback cannot hand it back.
        v_skipped := v_skipped + 1;
      end if;
    end loop;
  end loop;

  raise notice '--- Lockdown: % direct INSERT/UPDATE grant(s) removed from authenticated, % already absent. SELECT untouched. ---',
    v_removed, v_skipped;

  -- ⚠️ On a first apply this must be 8 -- four tables times two privileges.
  --    Anything less means the starting state was not what the audit reported,
  --    and the operator should understand why before going further. It is a
  --    NOTICE rather than an exception because a re-apply legitimately removes
  --    zero (see the idempotency note below).
  if v_removed <> 8 and v_removed <> 0 then
    raise warning '⚠️ Expected 8 removals on a first apply, or 0 on a re-apply. Got %. Check the audit''s starting state.', v_removed;
  end if;
end $$;

-- ============================================================================
-- PART 4 -- Closing assertions. Inside the transaction, so a violation rolls
-- the whole thing back and leaves the database exactly as it was.
-- ============================================================================
do $$
declare v_n int; v_names text;
begin
  -- 4a. The lockdown actually happened.
  select count(*) into v_n
  from pg_class cl
  join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a
  join pg_roles g on g.oid = a.grantee
  where n.nspname = 'app_audit'
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')
    and g.rolname = 'authenticated' and a.privilege_type in ('INSERT','UPDATE');
  if v_n <> 0 then
    raise exception 'FAIL: `authenticated` still holds % direct INSERT/UPDATE grant(s) on the settlement tables.', v_n;
  end if;

  -- 4b. ⚠️ SELECT SURVIVED. The single most damaging way this file could go
  --     wrong is to take reads down with it.
  select count(*) into v_n
  from pg_class cl
  join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a
  join pg_roles g on g.oid = a.grantee
  where n.nspname = 'app_audit'
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')
    and g.rolname = 'authenticated' and a.privilege_type = 'SELECT';
  if v_n <> 4 then
    raise exception 'FAIL: `authenticated` holds SELECT on % of the 4 settlement tables. This migration must not touch reads.', v_n;
  end if;

  -- 4c. DELETE is still absent -- it was absent before, and nothing here grants.
  select count(*) into v_n
  from pg_class cl
  join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a
  left join pg_roles g on g.oid = a.grantee
  where n.nspname = 'app_audit'
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')
    and coalesce(g.rolname,'PUBLIC') in ('authenticated','PUBLIC') and a.privilege_type = 'DELETE';
  if v_n <> 0 then
    raise exception 'FAIL: DELETE is reachable on the settlement tables (% grant(s)).', v_n;
  end if;

  -- 4d. service_role keeps all three. 4 tables x 3 privileges = 12.
  select count(*) into v_n
  from pg_class cl
  join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a
  join pg_roles g on g.oid = a.grantee
  where n.nspname = 'app_audit'
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')
    and g.rolname = 'service_role' and a.privilege_type in ('INSERT','UPDATE','DELETE');
  if v_n <> 12 then
    raise exception 'FAIL: service_role holds % of the expected 12 INSERT/UPDATE/DELETE grants on the settlement tables.', v_n;
  end if;

  -- 4e. Stage 2A's policies are untouched, and RLS is still on.
  select count(*) into v_n from pg_policies
  where schemaname = 'app_audit'
    and tablename in ('payment','payment_allocation','receipt','receipt_allocation');
  if v_n <> 12 then
    raise exception 'FAIL: Stage 2A''s policies on the settlement tables now number %. This migration must not touch them.', v_n;
  end if;

  select count(*) into v_n from pg_class cl join pg_namespace n on n.oid = cl.relnamespace
  where n.nspname = 'app_audit' and cl.relrowsecurity
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation');
  if v_n <> 4 then
    raise exception 'FAIL: RLS is no longer enabled on all four settlement tables (%).', v_n;
  end if;

  -- 4f. ⚠️ EVERYTHING OUTSIDE THIS MIGRATION'S SCOPE IS **UNCHANGED** -- compared
  --     against the photograph taken in PART 1b, not against a hardcoded
  --     expectation. This works identically whether Stage 2B is installed here
  --     or not, and it catches a change in either direction.
  select
    (select count(*) from unnest(array[
        'fn_mfin_create_ar_invoice(jsonb, jsonb)',
        'fn_mfin_create_ap_invoice(jsonb, jsonb)',
        'fn_mfin_update_ar_invoice(uuid, jsonb)',
        'fn_mfin_update_ap_invoice(uuid, jsonb)']) as f
      where to_regprocedure('app_audit.' || f) is not null)
    || '/' ||
    (select count(*) from pg_class cl
       join pg_namespace n on n.oid = cl.relnamespace
       cross join lateral aclexplode(cl.relacl) a
       join pg_roles g on g.oid = a.grantee
      where n.nspname = 'app_audit'
        and cl.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
        and g.rolname = 'authenticated'
        and a.privilege_type in ('INSERT','UPDATE'))
  into v_names;

  if v_names <> (select stage2b_rpcs || '/' || invoice_write_grants from pg_temp.tmp_lockdown_before) then
    raise exception
      'FAIL: state outside this migration''s scope changed. Stage 2B RPCs / invoice write grants were %, are now %. '
      'This file must touch neither.',
      (select stage2b_rpcs || '/' || invoice_write_grants from pg_temp.tmp_lockdown_before), v_names;
  end if;

  raise notice 'Assertions passed: settlement INSERT/UPDATE closed, SELECT intact (4), DELETE absent, service_role intact (12), 12 policies intact, everything out of scope unchanged (%).', v_names;
end $$;

-- ============================================================================
-- PART 5 -- What this leaves behind.
-- ============================================================================
do $$
begin
  raise notice '';
  raise notice '--- Settlement direct-write lockdown applied ---';
  raise notice 'payment, payment_allocation, receipt and receipt_allocation now refuse a direct';
  raise notice 'INSERT or UPDATE from `authenticated` with 42501 -- loudly, not as a silent zero rows.';
  raise notice '';
  raise notice '⚠️ THESE FOUR TABLES NOW HAVE NO CLIENT WRITE PATH AT ALL. That is intended: no RPC,';
  raise notice '   gateway, service or form writes them today, so nothing breaks. Stage 2C supplies';
  raise notice '   the write path, and until it does, unwritable is the correct state for a financial';
  raise notice '   table nothing may legitimately write.';
  raise notice '';
  raise notice '⚠️ STILL TRUE, AND STILL STAGE 2C''S JOB: nothing maintains paid_txn_amount or';
  raise notice '   outstanding_txn_amount. They are correct today because no allocation exists --';
  raise notice '   and now, for the first time, because none CAN be written by a client.';
end $$;

commit;

notify pgrst, 'reload schema';
