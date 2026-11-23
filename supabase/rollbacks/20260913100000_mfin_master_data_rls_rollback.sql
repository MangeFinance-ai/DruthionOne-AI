-- Rollback for 20260913100000_mfin_master_data_rls.sql
--
-- ============================================================================
-- WHAT THIS UNDOES
-- ============================================================================
-- Drops exactly the policies the forward migration created, the six ownership
-- resolver functions it defined, and the table grants it issued. Nothing else.
--
-- ⚠️ IT DOES NOT DISABLE RLS. The forward migration ran `enable row level
--    security` on tables that already had it enabled -- the live audit shows RLS
--    on for every one of them -- so disabling it here would leave the database
--    LESS protected than before the migration ran. A rollback that opens a table
--    is not a rollback. After this file runs each table is back where it
--    started: RLS enabled, no policy, unreadable from a browser.
--
-- ⚠️ IT NEVER TOUCHES customer OR vendor. Those policies come from
--    20260911133000 and are not this migration's to remove. The name filter
--    below is scoped to this migration's own table list for exactly that reason
--    -- a blanket `drop policy where policyname like 'mfin_%'` would take them
--    too, and silently revoke every read and write on the only two MFIN tables
--    that currently work. The assertion at the bottom proves it did not.
--
-- ⚠️ IT NEVER TOUCHES THE STAGE 2 TABLES. ar_invoice, ap_invoice, payment,
--    receipt, journal_entry, posting_batch, their lines and documents are absent
--    from the list below because they were absent from the forward migration.
--
-- ⚠️ ORDER MATTERS. The resolver functions are dropped AFTER the policies that
--    call them. Reversing that would fail on the dependency, leaving a half-torn
--    -down database -- which is why both happen inside one transaction.
--
-- Idempotent: re-running after a successful rollback is a no-op.
--
--   psql "<session pooler connection string>" -v ON_ERROR_STOP=1 \
--     -f 20260913100000_mfin_master_data_rls_rollback.sql

begin;

-- The same eighteen tables the forward migration declared, repeated rather than
-- derived -- a rollback that discovers its own scope could drop a policy some
-- later migration added to one of these tables.
create temporary table tmp_rb_master (table_name text primary key) on commit drop;
insert into tmp_rb_master values
  -- direct
  ('legal_entity'), ('organization_location'), ('payment_term'), ('accounting_book'),
  ('chart_of_accounts'), ('fiscal_calendar'), ('tax_regime'), ('document_sequence'),
  ('project'), ('code_value'),
  -- inherited
  ('account'), ('fiscal_year'), ('accounting_period'), ('tax_category'),
  ('tax_jurisdiction'), ('tax_rate'),
  -- global, read-only
  ('currency'), ('code_list'),
  -- the two names the superseded discovery draft guessed at, so a database that
  -- ever ran that draft is cleaned up too. Absent tables are skipped.
  ('location'), ('org_location');

do $$
declare
  r record;
  v_dropped int := 0;
begin
  -- Drops only policies whose name matches the forward migration's own
  -- `mfin_<table>_<action>` convention, on a table in the list. A policy an
  -- operator added by hand under a different name survives, which is correct:
  -- this file did not create it.
  for r in
    select p.policyname, p.tablename
    from pg_policies p
    join tmp_rb_master m on m.table_name = p.tablename
    where p.schemaname = 'mfin'
      and p.policyname in (
        'mfin_' || p.tablename || '_select',
        'mfin_' || p.tablename || '_insert',
        'mfin_' || p.tablename || '_update',
        'mfin_' || p.tablename || '_delete'
      )
    order by p.tablename, p.policyname
  loop
    execute format('drop policy if exists %I on mfin.%I', r.policyname, r.tablename);
    v_dropped := v_dropped + 1;
    raise notice 'dropped %.%', r.tablename, r.policyname;
  end loop;

  -- Revoke the grants the forward migration issued. Only for tables that exist,
  -- and only from `authenticated` -- the role it granted to.
  for r in
    select m.table_name from tmp_rb_master m
    where to_regclass(format('mfin.%I', m.table_name)) is not null
  loop
    execute format('revoke select, insert, update, delete on mfin.%I from authenticated', r.table_name);
  end loop;

  raise notice '--- Stage 1 master-data RLS rolled back: % policies dropped ---', v_dropped;
  raise notice 'RLS remains ENABLED on every table. Each is back to enabled-with-no-policy, i.e. unreadable from a browser -- the state it was in before the migration.';
end $$;

-- The ownership resolvers, dropped now that nothing references them.
drop function if exists mfin.fn_mfin_org_of_chart_of_accounts(uuid);
drop function if exists mfin.fn_mfin_org_of_fiscal_calendar(uuid);
drop function if exists mfin.fn_mfin_org_of_fiscal_year(uuid);
drop function if exists mfin.fn_mfin_org_of_tax_regime(uuid);
drop function if exists mfin.fn_mfin_org_of_tax_rate(uuid, uuid);
drop function if exists mfin.fn_mfin_is_active_app_user();

-- ⚠️ NOT dropped: fn_has_interface_privilege_in_org and
--    fn_effective_interface_privileges. They belong to 20260904120000 and
--    20260906150000, the customer/vendor policies still call them, and removing
--    them here would break the only two MFIN tables that work.

-- Prove the two tables this file must never have touched are intact.
do $$
declare v_count int;
begin
  select count(*) into v_count from pg_policies
  where schemaname = 'mfin' and tablename in ('customer', 'vendor');
  if v_count < 8 then
    raise exception 'customer/vendor now hold only % policies; 20260911133000 created 8. This rollback must not have touched them.', v_count;
  end if;
  raise notice 'customer/vendor policies intact (% found).', v_count;

  -- And that nothing this file was supposed to remove is still there.
  select count(*) into v_count from pg_policies p
  join tmp_rb_master m on m.table_name = p.tablename
  where p.schemaname = 'mfin' and p.policyname like 'mfin_%';
  if v_count > 0 then
    raise exception 'FAIL: % mfin_ policies remain on the rolled-back tables.', v_count;
  end if;
  raise notice 'no mfin_ policies remain on the 18 master-data tables.';
end $$;

commit;

notify pgrst, 'reload schema';
