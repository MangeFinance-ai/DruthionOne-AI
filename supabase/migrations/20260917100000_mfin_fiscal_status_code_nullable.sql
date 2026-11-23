-- Druthion One -- the fiscal lifecycle column stops demanding a value it defines.
--
-- ============================================================================
-- WHAT THIS DOES
-- ============================================================================
-- Drops NOT NULL from exactly two columns:
--
--     mfin.fiscal_year.status_code
--     mfin.accounting_period.status_code
--
-- and documents both with COMMENT ON COLUMN.
--
-- Nothing else. No other column, no table, no policy, no grant, no function, no
-- index, no constraint, no row. It does not backfill and it does not delete.
--
-- ============================================================================
-- ⚠️ WHY -- AND WHY THIS IS NOT "WEAKENING A CONSTRAINT"
-- ============================================================================
-- Reproduced live, on the Administration screen, with a correct payload:
--
--     23502  null value in column "status_code" of relation "fiscal_year"
--            violates not-null constraint
--
-- The live audit that followed found, on BOTH tables:
--
--     status_code  text NOT NULL   <- no default
--     status       text NOT NULL   DEFAULT 'ACTIVE'
--     opened_at    timestamptz NULL
--     closed_at    timestamptz NULL
--
--   * no CHECK constraint defining the permitted values
--   * no FK to a lifecycle or status lookup table
--   * no enum or domain type
--   * no trigger
--   * no server-side default
--   * no RPC or function owning lifecycle transitions
--   * no open/close workflow anywhere in the product
--
-- The only constraints on either table are a primary key and one foreign key.
--
-- ⚠️ SO THE COLUMN DEMANDED A VALUE WHILE DEFINING NONE. That is not a
--    constraint protecting an invariant -- it is a NOT NULL with no vocabulary
--    behind it, which can only be satisfied by inventing a string. Dropping it
--    removes a requirement that had no meaning; it does not remove a rule.
--
-- ⚠️ THE ALTERNATIVE WAS WORSE, AND THIS IS THE PART WORTH READING.
--    The cheap repair is to have the client send 'OPEN'. Doing that would:
--
--      (a) INVENT THE VOCABULARY. No CHECK, enum or lookup says 'OPEN' is a
--          legal code, so the first code anyone writes silently becomes the
--          convention -- established by whichever statement ran first rather
--          than by a decision.
--      (b) FAIL OPEN LATER. Every gate that will eventually be written against
--          this column reads like `status_code <> 'CLOSED'`. An unrecognised
--          code sails straight through such a test. A guessed vocabulary is
--          not a harmless placeholder; it is a future permission check that
--          passes when it should refuse.
--      (c) CONTRADICT ITS OWN ROW. `opened_at` is nullable and nothing sets it.
--          A year written as 'OPEN' with `opened_at IS NULL` claims a state it
--          has no record of ever entering.
--
--    NULL says the one true thing: the lifecycle state is not yet recorded,
--    because the lifecycle is not yet defined.
--
-- ============================================================================
-- ⚠️ WHAT THIS FILE WILL NOT DO
-- ============================================================================
--   * It does not touch `status`. That column is the row's own activation flag
--     -- ACTIVE / INACTIVE, the same as every other master-data table -- it is
--     NOT NULL with a default, it works, and the two are different facts. A
--     closed period is not an inactive record.
--   * It does not touch `opened_at` or `closed_at`. Both are already nullable
--     and both are the server's record of when a transition happened.
--   * It does not DROP `status_code`. The column is reserved, not unwanted;
--     dropping it would have to be undone by the lifecycle work.
--   * It does not add a CHECK. Constraining a vocabulary nobody has defined
--     would be the same invention by another route. The CHECK is the FIRST
--     thing the lifecycle contract should add -- see the closing notice.
--   * It does not backfill, default or otherwise populate a single row.
--   * It touches no other schema and no other table.
--
-- ============================================================================
-- ⚠️ ZERO ROWS, AND WHY THAT IS RECORDED RATHER THAN RELIED ON
-- ============================================================================
-- The live audit reports fiscal_year = 0 rows, accounting_period = 0 rows.
-- Relaxing NOT NULL is safe at any row count -- every existing row already
-- satisfies a weaker constraint -- so this migration does NOT require zero rows
-- and does not check for it. The count matters to the ROLLBACK, which cannot
-- restore NOT NULL over a NULL, and that file checks for itself.
--
-- Schema: mfin. Idempotent. Reversible.
-- Rollback: rollbacks/20260917100000_mfin_fiscal_status_code_nullable_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- PREFLIGHT. Refuse rather than proceed on anything unexpected.
-- ============================================================================
do $$
declare
  v_missing text;
  v_cols    int;
  v_checks  text;
begin
  -- 1a. Both tables exist. They are created outside this repository, so their
  --     presence is asserted rather than assumed.
  select string_agg(t, ', ' order by t) into v_missing
  from unnest(array['fiscal_year','accounting_period']) as t
  where to_regclass('mfin.' || quote_ident(t)) is null;

  if v_missing is not null then
    raise exception
      'Fiscal table(s) missing from mfin: %. This migration alters columns on tables it did not '
      'create and cannot proceed without them. Nothing was changed.', v_missing;
  end if;

  -- 1b. Both `status_code` columns exist, and both are `text`.
  --
  --     ⚠️ A `status_code` that had meanwhile become an enum or a domain would
  --        mean somebody defined the vocabulary after the audit was taken, and
  --        this migration would be operating on a different contract than the
  --        one it was written against.
  select count(*) into v_cols
  from information_schema.columns
  where table_schema = 'mfin'
    and table_name in ('fiscal_year','accounting_period')
    and column_name = 'status_code'
    and data_type = 'text';

  if v_cols <> 2 then
    raise exception
      'Expected `status_code text` on both fiscal_year and accounting_period; found % such column(s). The '
      'schema is not in the state this migration was written for -- re-run the lifecycle audit before '
      'continuing. Nothing was changed.', v_cols;
  end if;

  -- 1c. ⚠️ NO CHECK CONSTRAINT MENTIONS `status_code`. THIS IS THE LOAD-BEARING
  --     PREFLIGHT, AND IT GUARDS THE MIGRATION'S ENTIRE PREMISE.
  --
  --     The justification above is "the column demands a value while defining
  --     none". If a CHECK has appeared since the audit, then a vocabulary DOES
  --     exist, the premise is false, and the right answer is to send the
  --     canonical initial code rather than to drop NOT NULL. Proceeding anyway
  --     would relax a constraint that had by then acquired a meaning.
  select string_agg(con.conrelid::regclass::text || ': ' || con.conname, ', ' order by con.conname)
    into v_checks
  from pg_constraint con
  join pg_class t on t.oid = con.conrelid
  join pg_namespace n on n.oid = t.relnamespace
  where n.nspname = 'mfin'
    and t.relname in ('fiscal_year','accounting_period')
    and con.contype = 'c'
    and pg_get_constraintdef(con.oid) ilike '%status_code%';

  if v_checks is not null then
    raise exception
      'A CHECK constraint now references status_code (%). That means a lifecycle vocabulary has been defined '
      'since this migration was written, so dropping NOT NULL is no longer the correct response -- the create '
      'path should send the canonical initial code instead. Nothing was changed.', v_checks;
  end if;

  raise notice 'Preflight passed: both tables present, both status_code columns are text, no CHECK defines their values.';
end $$;

-- ============================================================================
-- PART 1b -- Photograph what this migration must NOT change.
--
-- ⚠️ MEASURED, NOT ASSERTED AGAINST A HARDCODED EXPECTATION. The claim is
--    "everything except those two NOT NULLs is unchanged", and unchanged is
--    what PART 4 checks -- whatever the starting numbers happen to be, and in
--    both directions.
-- ============================================================================
drop table if exists pg_temp.tmp_fiscal_nullable_before;
create temporary table pg_temp.tmp_fiscal_nullable_before as
select
  -- Every column of both tables with its nullability, as one string. The two
  -- `status_code` entries are expected to flip; nothing else may move, and a
  -- column appearing or disappearing shows up here too.
  (select string_agg(table_name || '.' || column_name || '=' || is_nullable, ',' order by table_name, column_name)
     from information_schema.columns
    where table_schema = 'mfin'
      and table_name in ('fiscal_year','accounting_period'))                    as columns_before,
  -- The row counts, so "did not backfill and did not delete" is provable.
  (select count(*) from mfin.fiscal_year)                              as fiscal_year_rows,
  (select count(*) from mfin.accounting_period)                        as accounting_period_rows,
  -- Constraints and policies, so "touched neither" is provable.
  (select count(*) from pg_constraint con
     join pg_class t on t.oid = con.conrelid
     join pg_namespace n on n.oid = t.relnamespace
    where n.nspname = 'mfin'
      and t.relname in ('fiscal_year','accounting_period'))                     as constraints_before,
  (select count(*) from pg_policies
    where schemaname = 'mfin'
      and tablename in ('fiscal_year','accounting_period'))                     as policies_before;

-- ============================================================================
-- PART 2 -- The change. Two statements.
--
-- ⚠️ `DROP NOT NULL` IS IDEMPOTENT IN POSTGRESQL. Running it on a column that
--    is already nullable is a no-op, not an error, so no `if exists` guard is
--    needed and adding one would only hide a missing column that PART 1 has
--    already proved present.
-- ============================================================================
alter table mfin.fiscal_year
  alter column status_code drop not null;

alter table mfin.accounting_period
  alter column status_code drop not null;

-- ============================================================================
-- PART 3 -- Say what the column is FOR, in the database, where the next person
--           to open it will actually look.
--
-- ⚠️ THE COMMENT IS PART OF THE CHANGE, NOT DECORATION. Without it, a nullable
--    `status_code` with every row NULL reads as an abandoned column, and the
--    next person's reasonable instinct is to drop it -- which the lifecycle
--    work would then have to undo.
-- ============================================================================
comment on column mfin.fiscal_year.status_code is
  'RESERVED for the fiscal lifecycle contract, which has NOT been defined. '
  'NULL means the lifecycle state is not recorded -- there is no vocabulary for this column: no CHECK, '
  'no enum, no lookup table, no function and no open/close workflow define its permitted values. '
  'Do NOT write a value here until that contract exists, and do NOT infer one from the column name: '
  'a guessed code becomes the convention by accident, and any later gate written as '
  '`status_code <> ''CLOSED''` lets an unrecognised code straight through. '
  'This is NOT mfin.fiscal_year.status, which is the row''s own ACTIVE/INACTIVE activation flag '
  'and is unrelated -- a closed year is not an inactive record. '
  'See claude/fiscal-year-status-code-trace.md.';

comment on column mfin.accounting_period.status_code is
  'RESERVED for the fiscal lifecycle contract, which has NOT been defined. '
  'NULL means the lifecycle state is not recorded -- there is no vocabulary for this column: no CHECK, '
  'no enum, no lookup table, no function and no open/close workflow define its permitted values. '
  'Do NOT write a value here until that contract exists, and do NOT infer one from the column name: '
  'a guessed code becomes the convention by accident, and any later gate written as '
  '`status_code <> ''CLOSED''` lets an unrecognised code straight through. '
  'This is NOT mfin.accounting_period.status, which is the row''s own ACTIVE/INACTIVE activation '
  'flag and is unrelated -- a closed period is not an inactive record. '
  'See claude/fiscal-year-status-code-trace.md.';

-- Both are already nullable and stay that way; saying so in the database stops
-- the next reader wondering whether their emptiness is the same defect.
comment on column mfin.fiscal_year.opened_at is
  'The server''s record of WHEN this year was opened. NULL until an open operation exists to set it -- '
  'see status_code. Never written by a client form.';
comment on column mfin.fiscal_year.closed_at is
  'The server''s record of WHEN this year was closed. NULL until a close operation exists to set it -- '
  'see status_code. Never written by a client form.';
comment on column mfin.accounting_period.opened_at is
  'The server''s record of WHEN this period was opened. NULL until an open operation exists to set it -- '
  'see status_code. Never written by a client form.';
comment on column mfin.accounting_period.closed_at is
  'The server''s record of WHEN this period was closed. NULL until a close operation exists to set it -- '
  'see status_code. Never written by a client form.';

-- ============================================================================
-- PART 4 -- Closing assertions. Prove what changed, and prove what did not.
-- ============================================================================
do $$
declare
  v_nullable  int;
  v_status    int;
  v_after     text;
  v_before    text;
  v_rows_now  text;
  v_rows_was  text;
  v_cons      int;
  v_pols      int;
begin
  -- 4a. Both target columns are now nullable. The change itself.
  select count(*) into v_nullable
  from information_schema.columns
  where table_schema = 'mfin'
    and table_name in ('fiscal_year','accounting_period')
    and column_name = 'status_code'
    and is_nullable = 'YES';

  if v_nullable <> 2 then
    raise exception 'FAIL: expected 2 nullable status_code columns; found %.', v_nullable;
  end if;

  -- 4b. ⚠️ THE GENERIC `status` IS UNTOUCHED -- still NOT NULL, still defaulted.
  --     This is the assertion that fails if somebody "simplifies" this file by
  --     relaxing both status columns, which would let a row exist with no
  --     activation state at all.
  select count(*) into v_status
  from information_schema.columns
  where table_schema = 'mfin'
    and table_name in ('fiscal_year','accounting_period')
    and column_name = 'status'
    and is_nullable = 'NO'
    and column_default is not null;

  if v_status <> 2 then
    raise exception
      'FAIL: the generic `status` column must remain NOT NULL with a default on both tables; % of 2 do. '
      'It is the row activation flag and is not part of this change.', v_status;
  end if;

  -- 4c. NOTHING ELSE about either table's columns moved. Compared against the
  --     photograph, with the two expected flips applied to it.
  select string_agg(table_name || '.' || column_name || '=' || is_nullable, ',' order by table_name, column_name)
    into v_after
  from information_schema.columns
  where table_schema = 'mfin'
    and table_name in ('fiscal_year','accounting_period');

  select replace(columns_before, 'status_code=NO', 'status_code=YES')
    into v_before from pg_temp.tmp_fiscal_nullable_before;

  if v_after <> v_before then
    raise exception
      E'FAIL: a column other than the two status_code NOT NULLs changed.\n  expected (before, with the two expected flips applied): %\n  actual (after): %',
      v_before, v_after;
  end if;

  -- 4d. ⚠️ NOT ONE ROW WAS WRITTEN OR REMOVED. "Does not backfill" proved
  --     rather than promised.
  select fiscal_year_rows || '/' || accounting_period_rows
    into v_rows_was from pg_temp.tmp_fiscal_nullable_before;
  select (select count(*) from mfin.fiscal_year) || '/' ||
         (select count(*) from mfin.accounting_period)
    into v_rows_now;

  if v_rows_now <> v_rows_was then
    raise exception
      'FAIL: row counts changed (fiscal_year/accounting_period were %, are now %). This migration must not '
      'write, backfill or delete a single row.', v_rows_was, v_rows_now;
  end if;

  -- 4e. No constraint was added or dropped -- in particular no CHECK was
  --     invented to stand in for the missing vocabulary. A NOT NULL is not a
  --     pg_constraint row, so this count is expected to be unchanged.
  select count(*) into v_cons
  from pg_constraint con
  join pg_class t on t.oid = con.conrelid
  join pg_namespace n on n.oid = t.relnamespace
  where n.nspname = 'mfin'
    and t.relname in ('fiscal_year','accounting_period');

  if v_cons <> (select constraints_before from pg_temp.tmp_fiscal_nullable_before) then
    raise exception
      'FAIL: the constraint count on these tables changed (% -> %). This migration adds and drops none -- '
      'defining a vocabulary is the lifecycle contract''s job, not this file''s.',
      (select constraints_before from pg_temp.tmp_fiscal_nullable_before), v_cons;
  end if;

  -- 4f. RLS policies are untouched. Relaxing a column must not become a
  --     security change by accident.
  select count(*) into v_pols
  from pg_policies
  where schemaname = 'mfin'
    and tablename in ('fiscal_year','accounting_period');

  if v_pols <> (select policies_before from pg_temp.tmp_fiscal_nullable_before) then
    raise exception
      'FAIL: the RLS policy count on these tables changed (% -> %). This migration touches no policy.',
      (select policies_before from pg_temp.tmp_fiscal_nullable_before), v_pols;
  end if;

  raise notice
    'Assertions passed: 2 status_code columns nullable, both `status` still NOT NULL with a default, '
    'no other column changed, % row(s) unchanged, % constraint(s) unchanged, % policy/policies unchanged.',
    v_rows_now, v_cons, v_pols;
end $$;

-- ============================================================================
-- PART 5 -- What this leaves behind, and what it deliberately does not solve.
-- ============================================================================
do $$
begin
  raise notice '';
  raise notice '--- fiscal lifecycle column relaxed ---';
  raise notice 'fiscal_year.status_code and accounting_period.status_code are now nullable and commented.';
  raise notice 'Fiscal Year and Accounting Period creation can proceed; both send status_code as NULL.';
  raise notice '';
  raise notice '⚠️ THE LIFECYCLE IS STILL UNDEFINED. This migration unblocked creation. It did NOT';
  raise notice '   define what an open or closed year means, which codes are legal, who may transition';
  raise notice '   one, whether a closed period may be reopened, or whether closing a year closes the';
  raise notice '   periods inside it. Every one of those is still open.';
  raise notice '';
  raise notice '⚠️ WHEN THAT CONTRACT IS WRITTEN, THE FIRST THING IT SHOULD ADD IS A CHECK CONSTRAINT,';
  raise notice '   so the vocabulary becomes a property of the DATABASE rather than of whichever';
  raise notice '   statement last wrote a row. Both tables are empty today, so that constraint is free';
  raise notice '   now and gets more expensive with every row.';
  raise notice '';
  raise notice '⚠️ STILL BLOCKED BEHIND IT: the invoice period-open gate. Nothing can refuse a posting';
  raise notice '   into a closed period while "closed" has no definition.';
end $$;

commit;

notify pgrst, 'reload schema';
