-- Rollback for 20260917100000_mfin_fiscal_status_code_nullable.sql
--
-- ============================================================================
-- ⚠️ THIS RESTORES A NOT NULL THAT NOTHING CAN SATISFY.
-- ============================================================================
-- After this runs, `fiscal_year.status_code` and `accounting_period.status_code`
-- are NOT NULL again -- and there is still no default, no CHECK, no enum, no
-- lookup table, no trigger and no function that supplies a value. So Fiscal Year
-- and Accounting Period creation go back to failing with
--
--     23502  null value in column "status_code" ... violates not-null constraint
--
-- for every user, every time. That is not a side effect of this rollback; it is
-- precisely the state the forward migration was written to end.
--
-- It exists because every migration here has a counterpart and an emergency
-- needs a way back, NOT because running it is ever a routine choice.
--
-- ============================================================================
-- ⚠️ IT FAILS LOUDLY RATHER THAN INVENTING VALUES. READ THIS BEFORE "FIXING" IT.
-- ============================================================================
-- Restoring NOT NULL over a table containing NULLs is impossible, and there are
-- exactly two ways to make it possible:
--
--   (a) write a value into those rows, or
--   (b) delete them.
--
-- BOTH ARE FORBIDDEN HERE, and the reasons are different.
--
--   (a) is the invention the forward migration exists to prevent. There is no
--       vocabulary for this column, so any value written here would be made up
--       -- and it would be made up INSIDE A ROLLBACK, the least visible place
--       in the system, where nobody would ever look for the origin of the
--       convention it established. 'OPEN' backfilled by a rollback script is
--       indistinguishable, a month later, from 'OPEN' that somebody decided.
--
--   (b) is financial data. A fiscal year or an accounting period is referenced
--       by invoices, document sequences and period balances. Deleting one to
--       satisfy a column constraint is not a rollback, it is data loss.
--
-- So PART 1 COUNTS the NULLs and REFUSES, naming how many and where. The
-- operator then makes a decision, in the open, with the rows in front of them.
-- A rollback that silently rewrites the data it is rolling back is worse than
-- one that stops.
--
-- ⚠️ AND IT REFUSES BEFORE CHANGING ANYTHING. The check runs first, inside the
--    same transaction as the ALTERs, so a refusal leaves the database exactly
--    as it found it -- not half-rolled-back with one table altered.
--
-- ============================================================================
-- WHAT IT DOES NOT TOUCH
-- ============================================================================
--   * `status` -- never altered by the forward migration, never altered here.
--   * `opened_at` / `closed_at` -- were already nullable before, and stay so.
--     ⚠️ Their comments are NOT removed: they describe columns this migration
--        never changed, so removing them would take away documentation the
--        forward file only happened to be the first to write.
--   * No policy, no grant, no function, no index, no constraint, no row.
--
-- Idempotent: re-running after a successful rollback is a no-op.
-- ============================================================================

begin;

do $$
begin
  raise warning '';
  raise warning '================================================================';
  raise warning 'RESTORING NOT NULL ON THE FISCAL LIFECYCLE COLUMNS.';
  raise warning 'Nothing supplies a value for them -- no default, no CHECK, no';
  raise warning 'function. Fiscal Year and Accounting Period creation will fail';
  raise warning 'with 23502 again, for every user, on every attempt.';
  raise warning '================================================================';
  raise warning '';
end $$;

-- ============================================================================
-- PART 1 -- ⚠️ REFUSE IF ANY ROW WOULD HAVE TO BE INVENTED OR DESTROYED.
--
-- This is the whole point of the file. It runs BEFORE either ALTER, so a
-- refusal changes nothing at all.
-- ============================================================================
do $$
declare
  v_missing  text;
  v_fy_null  bigint := 0;
  v_ap_null  bigint := 0;
  v_fy_total bigint := 0;
  v_ap_total bigint := 0;
begin
  -- The tables must still exist; this file alters columns on tables it did not
  -- create.
  select string_agg(t, ', ' order by t) into v_missing
  from unnest(array['fiscal_year','accounting_period']) as t
  where to_regclass('mfin.' || quote_ident(t)) is null;

  if v_missing is not null then
    raise exception
      'Fiscal table(s) missing from mfin: %. Nothing was changed.', v_missing;
  end if;

  select count(*), count(*) filter (where status_code is null)
    into v_fy_total, v_fy_null
  from mfin.fiscal_year;

  select count(*), count(*) filter (where status_code is null)
    into v_ap_total, v_ap_null
  from mfin.accounting_period;

  if v_fy_null > 0 or v_ap_null > 0 then
    raise exception
      E'REFUSED: % fiscal_year row(s) of % and % accounting_period row(s) of % have status_code IS NULL.\n'
      '\n'
      'NOT NULL cannot be restored over them, and this rollback will not make it possible, because both ways '
      'of doing so are wrong:\n'
      '  * Writing a value would INVENT the lifecycle vocabulary -- inside a rollback script, where nobody '
      'would ever find the origin of the convention it created. There is still no CHECK, enum, lookup or '
      'function defining a single legal code.\n'
      '  * Deleting the rows would destroy financial records that invoices, document sequences and period '
      'balances refer to.\n'
      '\n'
      'Nothing was changed. If you must proceed, decide explicitly what those rows'' lifecycle state IS, write '
      'it in a migration of its own that says so, and run this file afterwards.',
      v_fy_null, v_fy_total, v_ap_null, v_ap_total;
  end if;

  raise notice
    'Preflight passed: no NULL status_code in either table (fiscal_year % row(s), accounting_period % row(s)). '
    'NOT NULL can be restored without touching data.', v_fy_total, v_ap_total;
end $$;

-- ============================================================================
-- PART 1b -- Photograph what this rollback must NOT change.
-- ============================================================================
drop table if exists pg_temp.tmp_fiscal_rollback_before;
create temporary table pg_temp.tmp_fiscal_rollback_before as
select
  (select count(*) from mfin.fiscal_year)                              as fiscal_year_rows,
  (select count(*) from mfin.accounting_period)                        as accounting_period_rows,
  (select count(*) from information_schema.columns
    where table_schema = 'mfin'
      and table_name in ('fiscal_year','accounting_period')
      and column_name = 'status'
      and is_nullable = 'NO'
      and column_default is not null)                                           as status_notnull_defaulted,
  (select count(*) from pg_constraint con
     join pg_class t on t.oid = con.conrelid
     join pg_namespace n on n.oid = t.relnamespace
    where n.nspname = 'mfin'
      and t.relname in ('fiscal_year','accounting_period'))                     as constraints_before,
  (select count(*) from pg_policies
    where schemaname = 'mfin'
      and tablename in ('fiscal_year','accounting_period'))                     as policies_before;

-- ============================================================================
-- PART 2 -- Restore the two NOT NULLs.
--
-- ⚠️ `SET NOT NULL` is idempotent on an already-NOT NULL column, so re-running
--    this file after a successful rollback is a no-op rather than an error.
-- ============================================================================
alter table mfin.fiscal_year
  alter column status_code set not null;

alter table mfin.accounting_period
  alter column status_code set not null;

-- ============================================================================
-- PART 3 -- Remove the two comments the forward migration added to these
--           columns, so the database stops describing a state it is no longer
--           in.
--
-- ⚠️ ONLY THE TWO `status_code` COMMENTS. The `opened_at` / `closed_at`
--    comments describe columns this pair of migrations never altered, and they
--    are still true; dropping them would remove documentation as collateral
--    damage rather than as a rollback.
-- ============================================================================
comment on column mfin.fiscal_year.status_code is null;
comment on column mfin.accounting_period.status_code is null;

-- ============================================================================
-- PART 4 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_notnull int;
  v_status  int;
  v_rows    text;
  v_was     text;
  v_cons    int;
  v_pols    int;
begin
  select count(*) into v_notnull
  from information_schema.columns
  where table_schema = 'mfin'
    and table_name in ('fiscal_year','accounting_period')
    and column_name = 'status_code'
    and is_nullable = 'NO';

  if v_notnull <> 2 then
    raise exception 'FAIL: expected 2 NOT NULL status_code columns after rollback; found %.', v_notnull;
  end if;

  -- The generic activation flag is exactly as it was on the way in.
  select count(*) into v_status
  from information_schema.columns
  where table_schema = 'mfin'
    and table_name in ('fiscal_year','accounting_period')
    and column_name = 'status'
    and is_nullable = 'NO'
    and column_default is not null;

  if v_status <> (select status_notnull_defaulted from pg_temp.tmp_fiscal_rollback_before) then
    raise exception 'FAIL: the generic `status` column changed during rollback (% -> %).',
      (select status_notnull_defaulted from pg_temp.tmp_fiscal_rollback_before), v_status;
  end if;

  -- ⚠️ NOT ONE ROW WAS WRITTEN OR REMOVED. The claim this file is built around.
  select fiscal_year_rows || '/' || accounting_period_rows
    into v_was from pg_temp.tmp_fiscal_rollback_before;
  select (select count(*) from mfin.fiscal_year) || '/' ||
         (select count(*) from mfin.accounting_period)
    into v_rows;

  if v_rows <> v_was then
    raise exception
      'FAIL: row counts changed during rollback (were %, are now %). This file must never backfill or delete.',
      v_was, v_rows;
  end if;

  select count(*) into v_cons
  from pg_constraint con
  join pg_class t on t.oid = con.conrelid
  join pg_namespace n on n.oid = t.relnamespace
  where n.nspname = 'mfin'
    and t.relname in ('fiscal_year','accounting_period');

  if v_cons <> (select constraints_before from pg_temp.tmp_fiscal_rollback_before) then
    raise exception 'FAIL: the constraint count changed during rollback (% -> %).',
      (select constraints_before from pg_temp.tmp_fiscal_rollback_before), v_cons;
  end if;

  select count(*) into v_pols
  from pg_policies
  where schemaname = 'mfin'
    and tablename in ('fiscal_year','accounting_period');

  if v_pols <> (select policies_before from pg_temp.tmp_fiscal_rollback_before) then
    raise exception 'FAIL: the RLS policy count changed during rollback (% -> %).',
      (select policies_before from pg_temp.tmp_fiscal_rollback_before), v_pols;
  end if;

  raise notice
    'Rollback assertions passed: 2 status_code columns NOT NULL again, `status` unchanged, % row(s) unchanged, '
    '% constraint(s) unchanged, % policy/policies unchanged.', v_rows, v_cons, v_pols;
end $$;

-- ============================================================================
-- PART 5 -- What this leaves behind.
-- ============================================================================
do $$
begin
  raise notice '';
  raise notice '--- fiscal lifecycle column NOT NULL restored ---';
  raise notice '⚠️ Administration -> Fiscal & Periods -> New year and New period now fail again with';
  raise notice '   23502 on status_code, for every user, on every attempt. Nothing supplies a value.';
  raise notice '   The frontend sends status_code as NULL by design and must not be changed to send';
  raise notice '   a guess -- see claude/fiscal-year-status-code-trace.md.';
end $$;

commit;

notify pgrst, 'reload schema';
