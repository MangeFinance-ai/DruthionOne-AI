begin;

-- ============================================================================
-- ROLLBACK for 20260921100000_mfin_customer_legal_name
--
-- ⚠️ IT REFUSES WHILE ANY CUSTOMER HAS A LEGAL NAME RECORDED.
--
-- `drop column` destroys data irreversibly and silently: the values do not move
-- anywhere, no error is raised, and nothing afterwards can say what they were.
-- A registered legal entity name is something a person typed off a contract or
-- a filing — it is not derivable from anything else on the row, so once dropped
-- it is gone for good.
--
-- So this file counts first and refuses rather than proceeding, in the same
-- shape as 20260918100000's rollback: the operator is told how many rows would
-- lose data and is left to decide, rather than discovering it afterwards.
--
-- ⚠️ AND AN EMPTY COLUMN IS SAFE TO DROP, which is the case this exists to
--    serve — rolling back a migration that was applied minutes ago and never
--    used.
--
-- Re-runnable: dropping an absent column is a no-op.
-- ============================================================================

do $$
declare
  v_total bigint;
  v_named bigint;
  v_sample text;
begin
  if to_regclass('mfin.customer') is null then
    raise exception 'mfin.customer is missing. Nothing was changed.';
  end if;

  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'mfin' and table_name = 'customer' and column_name = 'legal_name'
  ) then
    raise notice 'customer.legal_name does not exist: this rollback is a no-op.';
    return;
  end if;

  select count(*), count(*) filter (where legal_name is not null and btrim(legal_name) <> '')
    into v_total, v_named
  from mfin.customer;

  if v_named > 0 then
    -- Name a few, so the refusal is actionable rather than just a number.
    select string_agg(c.customer_code, ', ' order by c.customer_code)
      into v_sample
    from (
      select customer_code from mfin.customer
      where legal_name is not null and btrim(legal_name) <> ''
      order by customer_code limit 5
    ) c;

    raise exception
      E'REFUSED: % of % customer row(s) have a legal_name recorded.\n'
      '\n'
      'Dropping the column would destroy those values with no way to recover them — a registered '
      'legal name is transcribed from a contract or a filing and is derivable from nothing else on '
      'the row.\n'
      'First customer code(s) affected: %.\n'
      '\n'
      'Nothing was changed. If you must proceed, export the column first:\n'
      '  select customer_code, legal_name from mfin.customer where legal_name is not null;\n'
      'then clear it deliberately and re-run this file.',
      v_named, v_total, coalesce(v_sample, '<none>');
  end if;

  raise notice 'Preflight passed: no customer has a legal_name recorded (% row(s) total).', v_total;
end $$;

drop table if exists pg_temp.tmp_customer_legal_name_rb_before;
create temporary table pg_temp.tmp_customer_legal_name_rb_before as
select
  (select count(*) from mfin.customer)                    as rows_before,
  (select count(*) from pg_policies
    where schemaname = 'mfin' and tablename = 'customer') as policies_before;

alter table mfin.customer
  drop column if exists legal_name;

-- ============================================================================
-- Closing assertions.
-- ============================================================================
do $$
declare b record; v_rows bigint; v_policies bigint; v_missing text;
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'mfin' and table_name = 'customer' and column_name = 'legal_name'
  ) then
    raise exception 'FAIL: customer.legal_name still exists after rollback.';
  end if;

  select string_agg(c.col, ', ') into v_missing
  from (values ('customer_name'), ('customer_code')) as c(col)
  where not exists (
    select 1 from information_schema.columns ic
    where ic.table_schema = 'mfin' and ic.table_name = 'customer' and ic.column_name = c.col);
  if v_missing is not null then
    raise exception 'FAIL: this rollback dropped %, which it does not own.', v_missing;
  end if;

  select * into b from pg_temp.tmp_customer_legal_name_rb_before;
  select count(*) into v_rows from mfin.customer;
  select count(*) into v_policies from pg_policies
   where schemaname = 'mfin' and tablename = 'customer';

  if v_rows <> b.rows_before or v_policies <> b.policies_before then
    raise exception 'FAIL: rows % -> %, policies % -> %. This rollback drops one empty column and nothing else.',
      b.rows_before, v_rows, b.policies_before, v_policies;
  end if;

  raise notice 'Rolled back: customer.legal_name dropped; % row(s) and % policy(ies) unchanged.', v_rows, v_policies;
end $$;

commit;
