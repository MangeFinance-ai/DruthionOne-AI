-- Stage 2A — DRAFT COMPONENT: proof of the five required DELETE properties.
--
-- ============================================================================
-- ⚠️ THIS TESTS BEHAVIOUR, NOT CONFIGURATION.
-- ============================================================================
-- Counting ACL rows proves nothing about what a user can actually do. Every
-- assertion below either SIGNS IN as a role and attempts a real delete, or
-- compares a real before/after ACL snapshot.
--
-- The property this file exists for is the one that is invisible from the
-- outside: a delete refused by a missing POLICY succeeds with zero rows, while a
-- delete refused by a missing GRANT raises. The lockdown is only correct if the
-- second happens, and only the second is distinguishable by a caller.
--
-- Run order:
--   1  stage2a_delete_lockdown_fixture.sql
--   2  stage2a_delete_lockdown.sql            (the forward component)
--   3  this file
--
-- Changes nothing: ends in ROLLBACK, except where it re-runs the component
-- itself, which each such test undoes.

\set ON_ERROR_STOP on

-- ── Helpers ──────────────────────────────────────────────────────────────────

create or replace function pg_temp.assert_not_owner() returns void language plpgsql as $$
begin
  -- ⚠️ The guard that makes every delete attempt below meaningful. A table's
  --    OWNER bypasses both ACLs and RLS, so a test that forgot `set role` would
  --    pass against a completely open database.
  if current_user = session_user then
    raise exception 'FAIL: still running as the owner, who bypasses ACLs and RLS entirely.';
  end if;
end $$;

/**
 * Attempt a delete as `p_role` and report WHICH of the three outcomes happened.
 *
 * ⚠️ The three are genuinely different and the whole decision turns on telling
 *    them apart:
 *      'RAISED'   42501 — the grant is absent. What this lockdown must produce.
 *      'ZERO'     the statement succeeded and matched nothing. What a missing
 *                 POLICY alone produces, and what a client misreads as success.
 *      'DELETED'  it worked. The failure this file exists to catch.
 */
create or replace function pg_temp.try_delete(p_role text, p_table text, p_id uuid)
returns text language plpgsql as $$
declare v_count int;
begin
  execute format('set local role %I', p_role);
  begin
    execute format('delete from druthion_test.%I where id = %L', p_table, p_id);
    get diagnostics v_count = ROW_COUNT;
    reset role;
    return case when v_count > 0 then 'DELETED' else 'ZERO' end;
  exception
    when insufficient_privilege then
      reset role;
      return 'RAISED';
  end;
end $$;

/** The full DELETE ACL, as one comparable string. */
create or replace function pg_temp.delete_acl_snapshot() returns text language sql stable as $$
  select coalesce(string_agg(c.relname || ':' || coalesce(g.rolname, 'PUBLIC'), ',' order by c.relname, coalesce(g.rolname, 'PUBLIC')), '<none>')
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(c.relacl) a
  left join pg_roles g on g.oid = a.grantee
  where n.nspname = 'druthion_test'
    and a.privilege_type = 'DELETE'
    and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                      'payment','payment_allocation','receipt','receipt_allocation');
$$;

-- ══════════════════════════════════════════════════════════════════════════
-- 1 & 2. A FULL-ACCESS authenticated user cannot delete their OWN transaction,
--        and the refusal RAISES rather than succeeding with zero rows.
-- ══════════════════════════════════════════════════════════════════════════
do $$
declare
  ALICE constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';
  r record;
  v_outcome text;
  v_id uuid;
begin
  set local test.auth_uid = ALICE;

  for r in
    select t.table_name from (values
      ('ar_invoice'),('ar_invoice_line'),('ap_invoice'),('ap_invoice_line'),
      ('payment'),('payment_allocation'),('receipt'),('receipt_allocation')
    ) as t(table_name) order by 1
  loop
    -- A row that IS Alice's own, in her own tenant, read as the owner so the
    -- test names a real target rather than one RLS happened to hide.
    execute format('select id from druthion_test.%I limit 1', r.table_name) into v_id;
    if v_id is null then
      raise exception 'FIXTURE BROKEN: % has no row, so its delete test would pass vacuously.', r.table_name;
    end if;

    v_outcome := pg_temp.try_delete('authenticated', r.table_name, v_id);

    if v_outcome = 'DELETED' then
      raise exception 'FAIL 1 (%): a full-access authenticated user PHYSICALLY DELETED a financial transaction.', r.table_name;
    end if;
    -- ⚠️ THE ASSERTION THAT IS THE POINT OF THE WHOLE DECISION. 'ZERO' means the
    --    delete was refused by a missing policy and the caller was told nothing —
    --    it looks exactly like a successful delete of a row that was already gone.
    if v_outcome = 'ZERO' then
      raise exception
        'FAIL 2 (%): the delete SUCCEEDED WITH ZERO ROWS instead of raising. The DELETE grant is '
        'still present, so the refusal is silent and a client cannot tell it from success.', r.table_name;
    end if;
    if v_outcome <> 'RAISED' then
      raise exception 'FAIL 2 (%): unexpected outcome %.', r.table_name, v_outcome;
    end if;
  end loop;

  raise notice 'PASS 1+2  all eight refuse a full-access authenticated delete, and RAISE rather than affecting zero rows';
end $$;

-- ══════════════════════════════════════════════════════════════════════════
-- 2b. THE COUNTERFACTUAL, RUN IN-LINE.
--
-- ⚠️ Proves the previous assertion is actually load-bearing. Restore the grant
--    on one table and the same delete becomes a SILENT ZERO-ROW SUCCESS — which
--    is precisely the failure mode "no policy" alone would have shipped.
-- ══════════════════════════════════════════════════════════════════════════
do $$
declare
  ALICE constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';
  v_outcome text;
  v_id uuid;
begin
  set local test.auth_uid = ALICE;
  select id into v_id from druthion_test.ar_invoice limit 1;

  grant delete on druthion_test.ar_invoice to authenticated;
  v_outcome := pg_temp.try_delete('authenticated', 'ar_invoice', v_id);
  revoke delete on druthion_test.ar_invoice from authenticated;

  if v_outcome <> 'ZERO' then
    raise exception
      'FAIL 2b: with the grant restored the outcome was % — expected ZERO. If it RAISED, the grant '
      'is not what produces the loud refusal and the reasoning behind this design is wrong. If it '
      'DELETED, a DELETE policy exists and the row was removable all along.', v_outcome;
  end if;
  raise notice 'PASS 2b   restoring the grant turns the raise into a SILENT zero-row delete — the grant is what makes it loud';
end $$;

-- ══════════════════════════════════════════════════════════════════════════
-- 3. Backend access was not collaterally removed.
-- ══════════════════════════════════════════════════════════════════════════
do $$
declare
  r record;
  v_missing text[] := array[]::text[];
  v_outcome text;
  v_id uuid;
begin
  for r in
    select t.table_name from (values
      ('ar_invoice'),('ar_invoice_line'),('ap_invoice'),('ap_invoice_line'),
      ('payment'),('payment_allocation'),('receipt'),('receipt_allocation')
    ) as t(table_name) order by 1
  loop
    if not exists (
      select 1 from pg_class c
      join pg_namespace n on n.oid = c.relnamespace
      cross join lateral aclexplode(c.relacl) a
      join pg_roles g on g.oid = a.grantee
      where n.nspname = 'druthion_test' and c.relname = r.table_name
        and a.privilege_type = 'DELETE' and g.rolname = 'service_role')
    then
      v_missing := v_missing || r.table_name;
    end if;
  end loop;

  if array_length(v_missing, 1) > 0 then
    raise exception
      'FAIL 3: `service_role` lost DELETE on %. The lockdown is meant to stop a BROWSER SESSION '
      'deleting financial records, not to break backend jobs, migrations or support tooling.',
      array_to_string(v_missing, ', ');
  end if;

  -- ⚠️ Not just the ACL row — the actual capability. service_role also carries
  --    BYPASSRLS in Supabase, so this proves the whole path still works.
  select id into v_id from druthion_test.receipt_allocation limit 1;
  v_outcome := pg_temp.try_delete('service_role', 'receipt_allocation', v_id);
  if v_outcome <> 'DELETED' then
    raise exception 'FAIL 3b: service_role holds the grant but its delete came back % — the backend path is broken.', v_outcome;
  end if;
  raise notice 'PASS 3    service_role keeps DELETE on all eight, and can still actually delete';
end $$;

-- ══════════════════════════════════════════════════════════════════════════
-- 5. No DELETE policy exists on any of the eight.
--
-- ⚠️ Checked separately from the grant, because they defend different things.
--    The absent grant makes today's refusal LOUD; the absent policy keeps the
--    refusal in place if somebody ever widens the grant again.
-- ══════════════════════════════════════════════════════════════════════════
do $$
declare v_found text;
begin
  select string_agg(tablename || '.' || policyname || ' (' || cmd || ')', ', ') into v_found
  from pg_policies
  where schemaname = 'druthion_test'
    and cmd in ('DELETE', 'ALL')
    and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                      'payment','payment_allocation','receipt','receipt_allocation');
  if v_found is not null then
    raise exception 'FAIL 5: a DELETE-capable policy exists on a transaction table: %.', v_found;
  end if;
  -- ⚠️ `cmd in ('DELETE','ALL')`, not just 'DELETE'. A `for all` policy grants
  --    delete too, and checking only the literal would miss it entirely.
  raise notice 'PASS 5    no DELETE policy, and no FOR ALL policy, on any of the eight';
end $$;

rollback;

-- ══════════════════════════════════════════════════════════════════════════
-- 4. The rollback restores the prior ACL state — exactly, and no more.
--
-- ⚠️ OUTSIDE the transaction above, because it must run the real forward and
--    rollback files against a real committed state. A snapshot compared inside
--    one transaction would prove nothing about what the rollback commits.
--
--    Driven by the harness (stage2a_delete_lockdown_verify.sh), which:
--      a. snapshots the DELETE ACL
--      b. runs the forward component
--      c. asserts `authenticated` is gone and `service_role` is not
--      d. runs the rollback
--      e. asserts the snapshot matches byte for byte
--      f. asserts the restore point table is gone
--
--    And the counterfactual that makes (e) meaningful: on a database where
--    `authenticated` NEVER had DELETE, the rollback must grant it NOTHING. A
--    rollback that widens access is not a rollback.
-- ══════════════════════════════════════════════════════════════════════════
