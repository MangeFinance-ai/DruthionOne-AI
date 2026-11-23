-- Rollback for 20260918100000_mfin_project_billing_type_nullable.sql
--
-- ============================================================================
-- ⚠️ THIS RESTORES A NOT NULL THAT NOTHING CAN SATISFY.
-- ============================================================================
-- After this runs, `project.billing_type_code` is NOT NULL again -- and there is
-- still no default, no CHECK, no enum, no lookup table, no trigger and no
-- function that supplies a value. So Administration -> Projects goes back to
-- failing with
--
--     23502  null value in column "billing_type_code" of relation "project"
--
-- for every user, every time. And because `fn_mfin_create_ar_invoice` requires a
-- project, Money In -> Customer Invoice goes back to a disabled Create button
-- reading "This organization needs a project before an invoice can be raised."
--
-- That is not a side effect of this rollback; it is precisely the state the
-- forward migration was written to end.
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
--       -- and it would be made up INSIDE A ROLLBACK, the least visible place in
--       the system, where nobody would ever look for the origin of the
--       convention it established. 'FIXED' backfilled by a rollback script is
--       indistinguishable, a month later, from 'FIXED' that somebody decided.
--
--   (b) is business data with inbound references. A project is pointed at by
--       `ar_invoice_line.project_id` and `ap_invoice_line.project_id`. Deleting
--       one to satisfy a column constraint is not a rollback, it is data loss --
--       and on a table an invoice line references, it is data loss the FK will
--       either refuse or cascade.
--
-- So PART 1 COUNTS the NULLs and REFUSES, naming how many and how many rows
-- exist. The operator then makes a decision, in the open, with the rows in front
-- of them. A rollback that silently rewrites the data it is rolling back is
-- worse than one that stops.
--
-- ⚠️ AND IT REFUSES BEFORE CHANGING ANYTHING. The check runs first, inside the
--    same transaction as the ALTER, so a refusal leaves the database exactly as
--    it found it.
--
-- ============================================================================
-- WHAT IT DOES NOT TOUCH
-- ============================================================================
--   * The other nine required columns -- never altered by the forward migration,
--     never altered here.
--   * No policy, no grant, no function, no index, no constraint, no row.
--
-- Idempotent: re-running after a successful rollback is a no-op.
-- ============================================================================

begin;

do $$
begin
  raise warning '';
  raise warning '================================================================';
  raise warning 'RESTORING NOT NULL ON project.billing_type_code.';
  raise warning 'Nothing supplies a value for it -- no default, no CHECK, no';
  raise warning 'function. Project creation will fail with 23502 again, and';
  raise warning 'Customer Invoice creation will be blocked behind it.';
  raise warning '================================================================';
  raise warning '';
end $$;

-- ============================================================================
-- PART 1 -- ⚠️ REFUSE IF ANY ROW WOULD HAVE TO BE INVENTED OR DESTROYED.
--
-- This is the whole point of the file. It runs BEFORE the ALTER, so a refusal
-- changes nothing at all.
-- ============================================================================
do $$
declare
  v_null  bigint := 0;
  v_total bigint := 0;
  v_lines bigint := 0;
begin
  if to_regclass('mfin.project') is null then
    raise exception 'mfin.project is missing. Nothing was changed.';
  end if;

  select count(*), count(*) filter (where billing_type_code is null)
    into v_total, v_null
  from mfin.project;

  if v_null > 0 then
    -- How many invoice lines point at the projects that would have to go, so the
    -- operator sees the cost of option (b) rather than guessing at it.
    select count(*) into v_lines
    from mfin.ar_invoice_line l
    join mfin.project p on p.id = l.project_id
    where p.billing_type_code is null;

    raise exception
      E'REFUSED: % project row(s) of % have billing_type_code IS NULL.\n'
      '\n'
      'NOT NULL cannot be restored over them, and this rollback will not make it possible, because both '
      'ways of doing so are wrong:\n'
      '  * Writing a value would INVENT the billing vocabulary -- inside a rollback script, where nobody '
      'would ever find the origin of the convention it created. There is still no CHECK, enum, lookup or '
      'function defining a single legal code.\n'
      '  * Deleting the rows would destroy business data. % ar_invoice_line row(s) already reference the '
      'affected projects.\n'
      '\n'
      'Nothing was changed. If you must proceed, decide explicitly what those projects'' billing type IS, '
      'write it in a migration of its own that says so, and run this file afterwards.',
      v_null, v_total, v_lines;
  end if;

  raise notice
    'Preflight passed: no NULL billing_type_code (project has % row(s)). NOT NULL can be restored '
    'without touching data.', v_total;
end $$;

-- ============================================================================
-- PART 1b -- Photograph what this rollback must NOT change.
-- ============================================================================
drop table if exists pg_temp.tmp_project_rollback_before;
create temporary table pg_temp.tmp_project_rollback_before as
select
  (select count(*) from mfin.project)                             as project_rows,
  (select count(*) from information_schema.columns
    where table_schema = 'mfin' and table_name = 'project'
      and column_name in ('organization_id','legal_entity_id','customer_id','project_code',
                          'project_name','payment_term_id','billing_currency_code',
                          'created_by','updated_by')
      and is_nullable = 'NO')                                              as required_not_null,
  (select count(*) from pg_constraint con
     join pg_class t on t.oid = con.conrelid
     join pg_namespace n on n.oid = t.relnamespace
    where n.nspname = 'mfin' and t.relname = 'project')            as constraints_before,
  (select count(*) from pg_policies
    where schemaname = 'mfin' and tablename = 'project')           as policies_before;

-- ============================================================================
-- PART 2 -- Restore the NOT NULL.
--
-- ⚠️ `SET NOT NULL` is idempotent on an already-NOT NULL column, so re-running
--    this file after a successful rollback is a no-op rather than an error.
-- ============================================================================
alter table mfin.project
  alter column billing_type_code set not null;

-- ============================================================================
-- PART 3 -- Remove the comment the forward migration added, so the database
--           stops describing a state it is no longer in.
-- ============================================================================
comment on column mfin.project.billing_type_code is null;

-- ============================================================================
-- PART 4 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_notnull  int;
  v_required int;
  v_rows     bigint;
  v_cons     int;
  v_pols     int;
begin
  select count(*) into v_notnull
  from information_schema.columns
  where table_schema = 'mfin' and table_name = 'project'
    and column_name = 'billing_type_code' and is_nullable = 'NO';

  if v_notnull <> 1 then
    raise exception 'FAIL: billing_type_code is not NOT NULL after rollback.';
  end if;

  -- The other nine are exactly as they were on the way in.
  select count(*) into v_required
  from information_schema.columns
  where table_schema = 'mfin' and table_name = 'project'
    and column_name in ('organization_id','legal_entity_id','customer_id','project_code',
                        'project_name','payment_term_id','billing_currency_code',
                        'created_by','updated_by')
    and is_nullable = 'NO';

  if v_required <> (select required_not_null from pg_temp.tmp_project_rollback_before) then
    raise exception 'FAIL: the other required project columns changed during rollback (% -> %).',
      (select required_not_null from pg_temp.tmp_project_rollback_before), v_required;
  end if;

  -- ⚠️ NOT ONE ROW WAS WRITTEN OR REMOVED. The claim this file is built around.
  select count(*) into v_rows from mfin.project;
  if v_rows <> (select project_rows from pg_temp.tmp_project_rollback_before) then
    raise exception
      'FAIL: the project row count changed during rollback (% -> %). This file must never backfill or '
      'delete.', (select project_rows from pg_temp.tmp_project_rollback_before), v_rows;
  end if;

  select count(*) into v_cons
  from pg_constraint con
  join pg_class t on t.oid = con.conrelid
  join pg_namespace n on n.oid = t.relnamespace
  where n.nspname = 'mfin' and t.relname = 'project';

  if v_cons <> (select constraints_before from pg_temp.tmp_project_rollback_before) then
    raise exception 'FAIL: the constraint count changed during rollback (% -> %).',
      (select constraints_before from pg_temp.tmp_project_rollback_before), v_cons;
  end if;

  select count(*) into v_pols
  from pg_policies where schemaname = 'mfin' and tablename = 'project';

  if v_pols <> (select policies_before from pg_temp.tmp_project_rollback_before) then
    raise exception 'FAIL: the RLS policy count changed during rollback (% -> %).',
      (select policies_before from pg_temp.tmp_project_rollback_before), v_pols;
  end if;

  raise notice
    'Rollback assertions passed: billing_type_code NOT NULL again, the other 9 unchanged, % row(s) '
    'unchanged, % constraint(s) unchanged, % policy/policies unchanged.', v_rows, v_cons, v_pols;
end $$;

-- ============================================================================
-- PART 5 -- What this leaves behind.
-- ============================================================================
do $$
begin
  raise notice '';
  raise notice '--- project.billing_type_code NOT NULL restored ---';
  raise notice '⚠️ Administration -> Projects -> New project now fails again with 23502 on';
  raise notice '   billing_type_code, for every user, on every attempt. Nothing supplies a value.';
  raise notice '⚠️ AND Money In -> Customer Invoice is blocked behind it: the Create button is';
  raise notice '   gated on the organization having at least one project.';
  raise notice '   The frontend sends no billing type by design and must not be changed to send';
  raise notice '   a guess -- see docs/project-billing-type-trace.md.';
end $$;

commit;

notify pgrst, 'reload schema';
