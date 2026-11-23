-- Stage 2A — DRAFT COMPONENT: the DELETE lockdown half.
--
-- ============================================================================
-- ⚠️ THIS IS NOT A MIGRATION AND IS NOT IN migrations/. DO NOT APPLY IT.
-- ============================================================================
-- It is the part of the Stage 2A migration that depends on NOTHING the pending
-- schema audit will tell us — only on the eight table names. It is written and
-- proven separately because ACL manipulation is the fiddliest thing in the whole
-- stage, and proving it in isolation beats debugging it tangled up with the
-- ownership-path work.
--
-- It folds into `2026…_mfin_transaction_rls.sql` verbatim once the audit lands.
--
-- ============================================================================
-- ⚠️ SUPERSEDED. IT HAS BEEN FOLDED IN, AND NOT VERBATIM. KEPT AS THE PROOF
--    RECORD ONLY — READ THE MIGRATION, NOT THIS, FOR WHAT SHIPS.
-- ============================================================================
-- Two things changed on the way in, both because the folded-in version had to
-- survive the migration's OWN select/insert/update grants:
--
--   1. The restore point is no longer `mfin_delete_grant_restore_point`. It is
--      `mfin_grant_restore_point`, with `privilege` and `change` columns, and it
--      records BOTH directions — privileges the migration granted as well as the
--      DELETE it revoked. This file's one-direction table is not what ships, and
--      applying this file alongside the migration would leave two restore
--      points, only one of which any rollback reads.
--
--   2. Why: the migration also issues `grant select, insert, update`. A rollback
--      that revokes those unconditionally strips grants that PRE-DATED the
--      migration. The round-trip test caught exactly that — `authenticated` came
--      back holding DELETE but having lost SELECT, INSERT and UPDATE. Recording
--      only what actually changed is the fix, and it is only expressible in a
--      two-direction table.
--
-- What this file proved and the migration kept unchanged: the PUBLIC and `anon`
-- preflight refusals, `aclexplode` over `information_schema`, and the reason the
-- REVOKE exists at all — a delete refused by a missing POLICY succeeds silently,
-- one refused by a missing GRANT raises 42501.
--
-- ============================================================================
-- WHAT IT DOES, AND WHY BOTH HALVES ARE NEEDED
-- ============================================================================
-- Financial transactions must not be physically deleted at this stage. Void and
-- reversal will arrive later as explicit UPDATE/status workflows once the
-- business semantics are defined; nothing here infers them.
--
-- The obvious implementation — "create no DELETE policy" — is HALF the job, and
-- the missing half is the one that matters:
--
--   Refused by            What the caller actually sees
--   ─────────────────     ────────────────────────────────────────────────────
--   a missing POLICY      the statement SUCCEEDS and affects ZERO rows. No error.
--   a missing GRANT       42501 permission denied. A hard, distinguishable error.
--
-- With RLS on and no DELETE policy, `delete from ar_invoice where id = …`
-- returns `DELETE 0`. Silently. A client that checks for an error and finds none
-- concludes the invoice was deleted — the "empty is not the same as refused"
-- defect this product keeps hunting, landing in the one place where being wrong
-- means believing a financial record is gone when it is not.
--
-- So: NO DELETE POLICY (so a delete stays refused even if the grant were later
-- widened) AND NO DELETE GRANT (so the refusal is loud). Same shape Stage 1 uses
-- for `currency` and `code_list`.
--
-- ============================================================================
-- ⚠️ WHAT IT MUST NOT TOUCH
-- ============================================================================
-- `service_role`, `postgres`, `supabase_admin` and the table owner keep whatever
-- they have. The revoke names `authenticated` and only `authenticated` — never
-- PUBLIC, never ALL, never a computed list. Backend jobs, migrations and support
-- tooling are not what this is protecting the books from.
--
-- ============================================================================
-- ⚠️ TWO WAYS THE REVOKE COULD SILENTLY ACHIEVE NOTHING
-- ============================================================================
-- Both are checked in PART 1, and both make this file REFUSE rather than adapt:
--
--   1. DELETE granted to PUBLIC. Every role inherits it, so revoking from
--      `authenticated` changes nothing and the lockdown would test green in a
--      fixture where PUBLIC holds nothing while production stays wide open.
--
--   2. DELETE granted to `anon`. An unauthenticated caller able to delete a
--      financial record is a live security hole, and quietly leaving it while
--      tightening `authenticated` would be the worst of both — it would look
--      handled.
--
-- Neither is revoked automatically. Revoking PUBLIC or `anon` privileges can
-- break things this file knows nothing about, so it reports and stops.

begin;

-- ============================================================================
-- The restore point.
--
-- ⚠️ "Roll back only what this migration actually removed" is impossible without
--    persisting what that was. Recomputing it later cannot distinguish a grant
--    this file revoked from one that never existed — and re-granting DELETE to
--    `authenticated` on a table that never had it would leave the database MORE
--    open than it started.
--
-- So the pre-state is recorded, in a table named for exactly this job so nobody
-- repurposes it. The rollback reads it, re-grants precisely those rows, empties
-- it and drops it.
-- ============================================================================
create table if not exists druthion_test.mfin_delete_grant_restore_point (
  migration      text        not null,
  table_name     text        not null,
  grantee        text        not null,
  recorded_at    timestamptz not null default now(),
  primary key (migration, table_name, grantee)
);

comment on table druthion_test.mfin_delete_grant_restore_point is
  'DELETE grants removed by a named migration, so its rollback can restore exactly those and no others. Written by the migration, emptied by its rollback.';

-- The eight, declared once. Repeated in the rollback rather than derived — see
-- the same note in the Stage 1 rollback.
create temporary table tmp_txn (table_name text primary key) on commit drop;
insert into tmp_txn values
  ('ar_invoice'), ('ar_invoice_line'),
  ('ap_invoice'), ('ap_invoice_line'),
  ('payment'), ('payment_allocation'),
  ('receipt'), ('receipt_allocation');

-- ============================================================================
-- PART 1 — PREFLIGHT: read the ACLs as they stand, report them, and refuse on
--          anything this file must not decide by itself.
--
-- ⚠️ `aclexplode(relacl)` rather than `information_schema.role_table_grants`.
--    The information_schema view only shows grants where an enabled role is the
--    grantor or grantee, so it can hide exactly the third-party grant that makes
--    this lockdown ineffective. The catalog shows everything.
--
-- ⚠️ A NULL `relacl` means DEFAULT privileges: owner has all, nobody else has
--    anything. It is not "no information" — it is a complete answer, and it
--    means there is no `authenticated` DELETE grant to remove.
-- ============================================================================
do $$
declare
  r record;
  v_missing text[] := array[]::text[];
  v_public  text[] := array[]::text[];
  v_anon    text[] := array[]::text[];
  v_any     boolean := false;
begin
  -- Every table must exist before anything is revoked anywhere.
  for r in select table_name from tmp_txn order by table_name loop
    if to_regclass(format('druthion_test.%I', r.table_name)) is null then
      v_missing := v_missing || r.table_name;
    end if;
  end loop;
  if array_length(v_missing, 1) > 0 then
    raise exception 'These transaction tables do not exist: %. Nothing was changed.',
      array_to_string(v_missing, ', ');
  end if;

  raise notice '--- DELETE privilege, as it stands, per table and grantee ---';
  for r in
    select c.relname                                   as table_name,
           coalesce(g.rolname, 'PUBLIC')               as grantee,
           a.privilege_type
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    join tmp_txn t on t.table_name = c.relname
    cross join lateral aclexplode(c.relacl) a
    left join pg_roles g on g.oid = a.grantee
    where n.nspname = 'druthion_test' and a.privilege_type = 'DELETE'
    order by c.relname, 2
  loop
    v_any := true;
    raise notice '  DELETE  % -> %', rpad(r.table_name, 20), r.grantee;
    if r.grantee = 'PUBLIC' then v_public := v_public || r.table_name; end if;
    if r.grantee = 'anon'   then v_anon   := v_anon   || r.table_name; end if;
  end loop;
  if not v_any then
    raise notice '  (none — every relacl is default or carries no DELETE grant)';
  end if;

  -- ⚠️ REFUSE. See the header: revoking from `authenticated` while PUBLIC holds
  --    DELETE changes nothing at all, and this file would report success.
  if array_length(v_public, 1) > 0 then
    raise exception
      'DELETE is granted to PUBLIC on: %. Revoking it from `authenticated` would achieve NOTHING, '
      'because every role inherits PUBLIC. Revoking PUBLIC privileges can break callers this '
      'migration knows nothing about, so it is not done automatically. Decide it deliberately, '
      'then re-run. Nothing was changed.',
      array_to_string(v_public, ', ');
  end if;

  -- ⚠️ REFUSE. An unauthenticated caller that can delete a financial record is a
  --    live hole; tightening `authenticated` around it would look like a fix.
  if array_length(v_anon, 1) > 0 then
    raise exception
      'DELETE is granted to `anon` on: %. That is an unauthenticated caller able to delete a '
      'financial record, and it is a bigger problem than the one this migration addresses. '
      'Fix it deliberately first. Nothing was changed.',
      array_to_string(v_anon, ', ');
  end if;

  raise notice 'Preflight passed: all eight tables exist, no PUBLIC or anon DELETE grant.';
end $$;

-- ============================================================================
-- PART 2 — RECORD, then REVOKE. In that order, and only for `authenticated`.
-- ============================================================================
do $$
declare
  r record;
  v_recorded int := 0;
begin
  -- ⚠️ Guarded. On a database without Supabase's roles there is nothing to
  --    revoke from, and `revoke … from authenticated` would raise.
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    raise notice 'Role `authenticated` does not exist here; nothing to revoke.';
    return;
  end if;

  for r in
    select c.relname as table_name
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    join tmp_txn t on t.table_name = c.relname
    cross join lateral aclexplode(c.relacl) a
    join pg_roles g on g.oid = a.grantee
    where n.nspname = 'druthion_test'
      and a.privilege_type = 'DELETE'
      and g.rolname = 'authenticated'
    order by c.relname
  loop
    -- ⚠️ RECORDED BEFORE IT IS REMOVED, and `on conflict do nothing` so a second
    --    apply cannot lose the first apply's record. The restore point is the
    --    only evidence that the grant ever existed.
    insert into druthion_test.mfin_delete_grant_restore_point (migration, table_name, grantee)
    values ('20260913_stage2a_transaction_rls', r.table_name, 'authenticated')
    on conflict (migration, table_name, grantee) do nothing;

    execute format('revoke delete on druthion_test.%I from authenticated', r.table_name);
    v_recorded := v_recorded + 1;
    raise notice 'REVOKED delete on %s from authenticated (recorded for rollback)', r.table_name;
  end loop;

  if v_recorded = 0 then
    raise notice 'No `authenticated` DELETE grant existed on any of the eight; nothing revoked, nothing recorded.';
  end if;
end $$;

-- ============================================================================
-- PART 3 — ASSERT THE POSTCONDITION, inside the transaction, so a violation
--          rolls the whole thing back.
-- ============================================================================
do $$
declare
  v_left text;
  v_policies text;
begin
  -- 1. `authenticated` holds no DELETE on any of the eight.
  select string_agg(c.relname, ', ' order by c.relname) into v_left
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  join tmp_txn t on t.table_name = c.relname
  cross join lateral aclexplode(c.relacl) a
  join pg_roles g on g.oid = a.grantee
  where n.nspname = 'druthion_test' and a.privilege_type = 'DELETE' and g.rolname = 'authenticated';
  if v_left is not null then
    raise exception 'FAIL: `authenticated` still holds DELETE on %. Nothing has been committed.', v_left;
  end if;

  -- 2. ⚠️ No DELETE POLICY on any of the eight. The grant is what makes a delete
  --    RAISE; the absent policy is what keeps it refused if the grant ever comes
  --    back. Asserting only the grant would miss half the decision.
  select string_agg(tablename || '.' || policyname, ', ') into v_policies
  from pg_policies p
  join tmp_txn t on t.table_name = p.tablename
  where p.schemaname = 'druthion_test' and p.cmd in ('DELETE', 'ALL');
  if v_policies is not null then
    raise exception
      'FAIL: a DELETE-capable policy exists on a transaction table: %. Financial transactions must '
      'not be deletable. Nothing has been committed.', v_policies;
  end if;

  raise notice 'Postcondition holds: no `authenticated` DELETE grant, and no DELETE policy, on any of the eight.';
end $$;

-- ============================================================================
-- PART 4 — REPORT what backend roles still hold, so the reviewer can see that
--          nothing was collaterally removed.
-- ============================================================================
do $$
declare r record; v_any boolean := false;
begin
  raise notice '--- DELETE privilege remaining after the lockdown (backend roles are expected here) ---';
  for r in
    select c.relname as table_name, coalesce(g.rolname, 'PUBLIC') as grantee
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    join tmp_txn t on t.table_name = c.relname
    cross join lateral aclexplode(c.relacl) a
    left join pg_roles g on g.oid = a.grantee
    where n.nspname = 'druthion_test' and a.privilege_type = 'DELETE'
    order by 2, 1
  loop
    v_any := true;
    raise notice '  %  still holds DELETE on %', rpad(r.grantee, 18), r.table_name;
  end loop;
  if not v_any then
    raise notice '  (none — only the table owner can delete, which no application role is)';
  end if;
  raise notice 'The table OWNER always bypasses both ACLs and RLS. That is Postgres, not a gap here.';
end $$;

commit;
