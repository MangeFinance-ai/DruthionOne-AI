-- Druthion One -- the project billing classification stops demanding a value it
-- does not define.
--
-- ============================================================================
-- WHAT THIS DOES
-- ============================================================================
-- Drops NOT NULL from exactly one column:
--
--     mfin.project.billing_type_code
--
-- and documents it with COMMENT ON COLUMN.
--
-- Nothing else. No other column, no table, no policy, no grant, no function, no
-- index, no constraint, no row. It does not backfill and it does not delete.
--
-- ============================================================================
-- ⚠️ WHY -- AND THE CONSUMER TRACE THAT JUSTIFIES IT
-- ============================================================================
-- Administration -> Projects cannot create a row. The live audit reports TEN
-- columns on `project` that are NOT NULL with no default:
--
--     organization_id        <- the session
--     legal_entity_id        <- a legal_entity picker
--     customer_id            <- a customer picker
--     project_code           <- typed
--     project_name           <- typed
--     billing_type_code      <- NOTHING. This column.
--     payment_term_id        <- a payment_term picker
--     billing_currency_code  <- a currency picker
--     created_by             <- auth.users.id
--     updated_by             <- auth.users.id
--
-- Nine of the ten have a legitimate source and the form now supplies all nine.
-- The tenth has no source because it has no MEANING yet:
--
--   * no CHECK constraint references it
--   * no enum type or domain exists in this database at all
--   * no code_list / code_value row defines a billing vocabulary -- and no
--     migration seeds a single code_list row
--   * no function, trigger or default writes it
--   * no document, test or migration names a candidate value
--
-- ⚠️ SO THE COLUMN DEMANDS A VALUE WHILE DEFINING NONE. That is the identical
--    shape as `fiscal_year.status_code` (migration 20260917100000), and it has
--    the identical answer: NULL is the only honest value, because every other
--    one would be invented.
--
-- ============================================================================
-- ⚠️ IT IS ALSO UNCONSUMED, AND THAT IS WHAT MAKES THIS SAFE RATHER THAN MERELY
--    NECESSARY. TRACED EXHAUSTIVELY:
-- ============================================================================
-- The ONLY production read of `mfin.project` in the entire database is
--
--     fn_mfin_assert_tenant_fk  (20260914100000:305)
--       when 'project' then select organization_id into v_owner
--                      from mfin.project where id = p_id;
--
-- One column, `organization_id`, for a tenancy check. Everything else naming
-- this table is an RLS policy or a grant, and those are about `organization_id`
-- too.
--
--   * no view or materialized view exists anywhere in this schema
--   * the only trigger in any migration is ACL auto-provisioning, on
--     `application_interface`
--   * the invoice RPCs carry `project_id` onto the LINE as a foreign key and
--     never read the project row beyond the tenancy assert
--   * there is no timesheet table, no project-billing routine and no report
--     that reads a billing type
--   * the frontend has no `billingTypeCode` in any type, payload or display --
--     every consumer uses the project's id, code or name
--
-- ⚠️ SO NOTHING BRANCHES ON THIS COLUMN. Relaxing it changes no behaviour that
--    exists; it removes a requirement that no code can satisfy and no code
--    reads.
--
-- ============================================================================
-- ⚠️ WHAT THIS FILE WILL NOT DO
-- ============================================================================
--   * It does not touch the other nine NOT NULL columns. All nine have a real
--     source and all nine stay required -- that is the point of relaxing only
--     the one that does not.
--   * It does not DROP `billing_type_code`. The column is RESERVED, not
--     unwanted; dropping it would have to be undone by the billing work.
--   * It does not add a CHECK. Constraining a vocabulary nobody has defined is
--     the same invention by another route. The CHECK is the FIRST thing the
--     billing contract should add -- see the closing notice.
--   * It does not add a DEFAULT. A default value is a classification somebody
--     chose, arriving through the back door.
--   * It does not backfill, and it writes no row.
--   * It touches no other schema and no other table.
--
-- ============================================================================
-- ZERO ROWS, AND WHY THAT IS RECORDED RATHER THAN RELIED ON
-- ============================================================================
-- The live audit reports project = 0 rows. Relaxing NOT NULL is safe at any row
-- count -- every existing row already satisfies a weaker constraint -- so this
-- migration does NOT require zero rows and does not check for it. The count
-- matters to the ROLLBACK, which cannot restore NOT NULL over a NULL, and that
-- file checks for itself.
--
-- Schema: mfin. Idempotent. Reversible.
-- Rollback: rollbacks/20260918100000_mfin_project_billing_type_nullable_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- PREFLIGHT. Refuse rather than proceed on anything unexpected.
-- ============================================================================
do $$
declare
  v_cols   int;
  v_checks text;
  v_others text;
begin
  -- 1a. The table exists. It is created outside this repository.
  if to_regclass('mfin.project') is null then
    raise exception
      'mfin.project is missing. This migration alters a column on a table it did not '
      'create and cannot proceed without it. Nothing was changed.';
  end if;

  -- 1b. The column exists and is still `text`.
  --
  --     ⚠️ A `billing_type_code` that had meanwhile become an enum or a domain
  --        would mean somebody defined the vocabulary after the audit was taken,
  --        and this migration would be operating on a different contract than
  --        the one it was written against.
  select count(*) into v_cols
  from information_schema.columns
  where table_schema = 'mfin'
    and table_name = 'project'
    and column_name = 'billing_type_code'
    and data_type = 'text';

  if v_cols <> 1 then
    raise exception
      'Expected `billing_type_code text` on mfin.project; found % such column(s). The schema '
      'is not in the state this migration was written for -- re-run the master-data contract audit '
      'before continuing. Nothing was changed.', v_cols;
  end if;

  -- 1c. ⚠️ NO CHECK CONSTRAINT MENTIONS IT. THIS IS THE LOAD-BEARING PREFLIGHT,
  --     AND IT GUARDS THE MIGRATION'S ENTIRE PREMISE.
  --
  --     The justification above is "the column demands a value while defining
  --     none". If a CHECK has appeared since the audit then a vocabulary DOES
  --     exist, the premise is false, and the right answer is to send the
  --     canonical code from the form rather than to drop NOT NULL. Proceeding
  --     anyway would relax a constraint that had by then acquired a meaning.
  select string_agg(con.conname, ', ' order by con.conname) into v_checks
  from pg_constraint con
  join pg_class t on t.oid = con.conrelid
  join pg_namespace n on n.oid = t.relnamespace
  where n.nspname = 'mfin'
    and t.relname = 'project'
    and con.contype = 'c'
    and pg_get_constraintdef(con.oid) ilike '%billing_type_code%';

  if v_checks is not null then
    raise exception
      'A CHECK constraint now references project.billing_type_code (%). That means a billing vocabulary '
      'has been defined since this migration was written, so dropping NOT NULL is no longer the correct '
      'response -- the Projects form should send the canonical code instead. Nothing was changed.',
      v_checks;
  end if;

  -- 1d. ⚠️ NO FOREIGN KEY EITHER. A FK to a lookup table would be a vocabulary
  --     by another mechanism, and the same reasoning applies.
  select string_agg(con.conname, ', ' order by con.conname) into v_checks
  from pg_constraint con
  join pg_class t on t.oid = con.conrelid
  join pg_namespace n on n.oid = t.relnamespace
  where n.nspname = 'mfin'
    and t.relname = 'project'
    and con.contype = 'f'
    and pg_get_constraintdef(con.oid) ilike '%billing_type_code%';

  if v_checks is not null then
    raise exception
      'A FOREIGN KEY now references project.billing_type_code (%), which defines its permitted values. '
      'Dropping NOT NULL is no longer the correct response. Nothing was changed.', v_checks;
  end if;

  -- 1e. ⚠️ THE OTHER NINE REQUIRED COLUMNS ARE STILL REQUIRED, AND MUST STAY SO.
  --
  --     Every one has a legitimate source and the Projects form supplies it.
  --     If any of them is ALREADY nullable, something else relaxed it and this
  --     migration is no longer the only thing changing this table -- which is
  --     worth stopping for, because the form is written against the contract
  --     this preflight describes.
  select string_agg(c.column_name, ', ' order by c.column_name) into v_others
  from information_schema.columns c
  where c.table_schema = 'mfin'
    and c.table_name = 'project'
    and c.column_name in ('organization_id','legal_entity_id','customer_id','project_code',
                          'project_name','payment_term_id','billing_currency_code',
                          'created_by','updated_by')
    and c.is_nullable = 'YES';

  if v_others is not null then
    raise exception
      'These project columns are already nullable and the Projects form treats them as required: %. '
      'Something other than this migration has changed this table. Nothing was changed.', v_others;
  end if;

  raise notice
    'Preflight passed: project.billing_type_code is text, no CHECK or FK defines its values, and the '
    'other nine required columns are all still NOT NULL.';
end $$;

-- ============================================================================
-- PART 1b -- Photograph what this migration must NOT change.
--
-- ⚠️ MEASURED, NOT ASSERTED AGAINST A HARDCODED EXPECTATION. The claim is
--    "everything except that one NOT NULL is unchanged", and unchanged is what
--    PART 4 checks -- whatever the starting numbers happen to be, and in both
--    directions.
-- ============================================================================
drop table if exists pg_temp.tmp_project_billing_before;
create temporary table pg_temp.tmp_project_billing_before as
select
  -- Every column of `project` with its nullability, as one string. The
  -- `billing_type_code` entry is expected to flip; nothing else may move, and a
  -- column appearing or disappearing shows up here too.
  (select string_agg(column_name || '=' || is_nullable, ',' order by column_name)
     from information_schema.columns
    where table_schema = 'mfin' and table_name = 'project')        as columns_before,
  (select count(*) from mfin.project)                             as project_rows,
  (select count(*) from pg_constraint con
     join pg_class t on t.oid = con.conrelid
     join pg_namespace n on n.oid = t.relnamespace
    where n.nspname = 'mfin' and t.relname = 'project')            as constraints_before,
  (select count(*) from pg_policies
    where schemaname = 'mfin' and tablename = 'project')           as policies_before;

-- ============================================================================
-- PART 2 -- The change. One statement.
--
-- ⚠️ `DROP NOT NULL` IS IDEMPOTENT IN POSTGRESQL. Running it on a column that is
--    already nullable is a no-op, not an error, so no `if exists` guard is
--    needed and adding one would only hide a missing column PART 1 has already
--    proved present.
-- ============================================================================
alter table mfin.project
  alter column billing_type_code drop not null;

-- ============================================================================
-- PART 3 -- Say what the column is FOR, in the database, where the next person
--           to open it will actually look.
--
-- ⚠️ THE COMMENT IS PART OF THE CHANGE, NOT DECORATION. Without it, a nullable
--    `billing_type_code` with every row NULL reads as an abandoned column, and
--    the next person's reasonable instinct is to drop it -- which the billing
--    work would then have to undo.
-- ============================================================================
comment on column mfin.project.billing_type_code is
  'RESERVED for the project billing classification, which has NOT been defined. '
  'NULL means the billing type is not recorded -- there is no vocabulary for this column: no CHECK, '
  'no enum, no domain, no lookup table, no code_list row and no function define its permitted values. '
  'Do NOT write a value here until that contract exists, and do NOT infer one from the column name: '
  'a guessed code becomes the convention by accident, and any later rule written against it inherits '
  'a classification nobody decided. '
  'Nothing reads this column today -- the only production read of this table is '
  'fn_mfin_assert_tenant_fk, which selects organization_id for a tenancy check. '
  'See docs/project-billing-type-trace.md.';

-- ============================================================================
-- PART 4 -- Closing assertions. Prove what changed, and prove what did not.
-- ============================================================================
do $$
declare
  v_nullable int;
  v_required int;
  v_after    text;
  v_before   text;
  v_rows     bigint;
  v_cons     int;
  v_pols     int;
begin
  -- 4a. The target column is now nullable. The change itself.
  select count(*) into v_nullable
  from information_schema.columns
  where table_schema = 'mfin' and table_name = 'project'
    and column_name = 'billing_type_code' and is_nullable = 'YES';

  if v_nullable <> 1 then
    raise exception 'FAIL: project.billing_type_code is not nullable after the ALTER.';
  end if;

  -- 4b. ⚠️ THE OTHER NINE ARE UNTOUCHED -- still NOT NULL. This is the assertion
  --     that fails if somebody "simplifies" this file by relaxing the whole
  --     table, which would let a project exist with no customer, no entity and
  --     no currency.
  select count(*) into v_required
  from information_schema.columns
  where table_schema = 'mfin' and table_name = 'project'
    and column_name in ('organization_id','legal_entity_id','customer_id','project_code',
                        'project_name','payment_term_id','billing_currency_code',
                        'created_by','updated_by')
    and is_nullable = 'NO';

  if v_required <> 9 then
    raise exception
      'FAIL: expected the other 9 required project columns to remain NOT NULL; % are. They all have a '
      'legitimate source and the Projects form supplies every one.', v_required;
  end if;

  -- 4c. NOTHING ELSE about the table's columns moved. Compared against the
  --     photograph, with the one expected flip applied to it.
  select string_agg(column_name || '=' || is_nullable, ',' order by column_name) into v_after
  from information_schema.columns
  where table_schema = 'mfin' and table_name = 'project';

  select replace(columns_before, 'billing_type_code=NO', 'billing_type_code=YES')
    into v_before from pg_temp.tmp_project_billing_before;

  if v_after <> v_before then
    raise exception
      E'FAIL: a column other than billing_type_code changed.\n  expected (before, with the one expected flip): %\n  actual (after): %',
      v_before, v_after;
  end if;

  -- 4d. ⚠️ NOT ONE ROW WAS WRITTEN OR REMOVED. "Does not backfill" proved rather
  --     than promised.
  select count(*) into v_rows from mfin.project;
  if v_rows <> (select project_rows from pg_temp.tmp_project_billing_before) then
    raise exception
      'FAIL: the project row count changed (% -> %). This migration must not write, backfill or delete '
      'a single row.', (select project_rows from pg_temp.tmp_project_billing_before), v_rows;
  end if;

  -- 4e. No constraint was added or dropped -- in particular no CHECK was
  --     invented to stand in for the missing vocabulary. A NOT NULL is not a
  --     pg_constraint row, so this count is expected to be unchanged.
  select count(*) into v_cons
  from pg_constraint con
  join pg_class t on t.oid = con.conrelid
  join pg_namespace n on n.oid = t.relnamespace
  where n.nspname = 'mfin' and t.relname = 'project';

  if v_cons <> (select constraints_before from pg_temp.tmp_project_billing_before) then
    raise exception
      'FAIL: the constraint count on project changed (% -> %). Defining a vocabulary is the billing '
      'contract''s job, not this file''s.',
      (select constraints_before from pg_temp.tmp_project_billing_before), v_cons;
  end if;

  -- 4f. RLS policies are untouched. Relaxing a column must not become a
  --     security change by accident.
  select count(*) into v_pols
  from pg_policies where schemaname = 'mfin' and tablename = 'project';

  if v_pols <> (select policies_before from pg_temp.tmp_project_billing_before) then
    raise exception 'FAIL: the RLS policy count on project changed (% -> %). This file touches no policy.',
      (select policies_before from pg_temp.tmp_project_billing_before), v_pols;
  end if;

  raise notice
    'Assertions passed: billing_type_code nullable, the other 9 required columns still NOT NULL, no '
    'other column changed, % row(s) unchanged, % constraint(s) unchanged, % policy/policies unchanged.',
    v_rows, v_cons, v_pols;
end $$;

-- ============================================================================
-- PART 5 -- What this leaves behind, and what it deliberately does not solve.
-- ============================================================================
do $$
begin
  raise notice '';
  raise notice '--- project billing classification relaxed ---';
  raise notice 'mfin.project.billing_type_code is now nullable and commented.';
  raise notice 'Administration -> Projects can create a project; the form sends no billing type.';
  raise notice '';
  raise notice 'UNBLOCKED BY THIS: Projects create, and therefore Money In -> Customer Invoice,';
  raise notice '   whose Create button is gated on the organization having at least one project.';
  raise notice '';
  raise notice '⚠️ THE BILLING MODEL IS STILL UNDEFINED. This migration unblocked creation. It did';
  raise notice '   NOT decide what a billing type is, which codes are legal, whether one is a';
  raise notice '   default, or how billing_type_code relates to customer_bill_rate, budget_amount,';
  raise notice '   total_hours and billable_hours -- four more columns on this table that no screen';
  raise notice '   renders and nothing reads.';
  raise notice '';
  raise notice '⚠️ WHEN THAT CONTRACT IS WRITTEN, THE FIRST THING IT SHOULD ADD IS A CHECK';
  raise notice '   CONSTRAINT, so the vocabulary becomes a property of the DATABASE rather than of';
  raise notice '   whichever statement last wrote a row. The table is empty today, so that';
  raise notice '   constraint is free now and gets more expensive with every project.';
end $$;

commit;

notify pgrst, 'reload schema';
