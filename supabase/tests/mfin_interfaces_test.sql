-- Druthion One -- verification for the MFIN prototype interface registration.
--
-- WHAT THIS PROVES
-- Facts about the database that the Vitest suite cannot reach: that exactly the four expected
-- screens are registered, under the right modules, carrying the right routes, and that nothing
-- belonging to Administration was disturbed.
--
-- IDENTITY OF A PROTOTYPE ROW
-- Matches the migration and rollback: `interface_code` is NOT known to be unique, so every
-- assertion resolves a row by the full tuple, never by code alone --
--
--     MFIN application  +  expected module_code  +  expected interface_code
--
-- A row carrying one of these codes under a different module is not a prototype row. It is not
-- counted, not inspected, and -- by assertion A -- is itself a failure.
--
-- IDEMPOTENCY
-- Assertion C requires each expected tuple to resolve to exactly one row. That holds the line
-- regardless of how a duplicate might arise -- a re-applied migration, a hand-written insert, a
-- bad merge -- so proving idempotency needs no deliberate double-apply and none is suggested
-- here. Re-applying a migration through the CLI would also desynchronise
-- supabase_migrations.schema_migrations, which is not a price worth paying for a test.
--
-- HOW TO RUN
--   psql "<session pooler connection string>" -v ON_ERROR_STOP=1 -f mfin_interfaces_test.sql
--
-- Changes nothing in druthion_test. The only writes are to a session-local temporary table, and
-- the whole script runs inside a transaction that ends in ROLLBACK.

\set ON_ERROR_STOP on

begin;

create temporary table tmp_mfin_expected (
  module_code    text not null,
  interface_code text not null,
  interface_type text not null,
  route          text not null,
  component_key  text not null,
  primary key (module_code, interface_code)
) on commit drop;

insert into tmp_mfin_expected values
  ('MIN00001',  'MI_INVOICE', 'PAGE', '/mfin/money-in/invoice',   'mfin.money_in.invoice'),
  ('MIN00001',  'MI_PAYMENT', 'PAGE', '/mfin/money-in/payment',   'mfin.money_in.payment'),
  ('MOUT00001', 'MO_INVOICE', 'PAGE', '/mfin/money-out/invoice',  'mfin.money_out.invoice'),
  ('MOUT00001', 'MO_PAYMENT', 'PAGE', '/mfin/money-out/payment',  'mfin.money_out.payment');

do $$
declare
  v_count int;
  v_detail text;
  r record;
begin
  -- ============================================================ A. no code/module conflicts
  -- Asserted FIRST. Every assertion after it assumes a prototype code means exactly one thing;
  -- a row bearing one of these codes under the wrong module would make the later counts read
  -- plausibly while describing the wrong rows.
  select count(*), string_agg(format('%s under module %s (interface_id=%s, expected %s)',
                                     ai.interface_code, m.module_code, ai.interface_id, e.module_code), '; ')
    into v_count, v_detail
  from druthion_test.application_interface ai
  join druthion_test.application app on app.application_id = ai.application_id
  join druthion_test.application_module m on m.module_id = ai.module_id
  join tmp_mfin_expected e on e.interface_code = ai.interface_code
  where app.application_code = 'MFIN'
    and app.status = true
    and m.module_code <> e.module_code;

  if v_count > 0 then
    raise exception 'FAIL: % conflicting row(s) carry a prototype interface_code under the wrong module: %', v_count, v_detail;
  end if;
  raise notice 'PASS  no prototype interface_code exists under an unexpected module';

  -- ============================================================ B. all four resolve
  -- Counted through the tuple join, so this asserts "the four expected tuples resolve", not
  -- "four rows under MFIN happen to carry these codes".
  select count(*) into v_count
  from tmp_mfin_expected e
  join druthion_test.application app on app.application_code = 'MFIN' and app.status = true
  join druthion_test.application_module m
    on m.application_id = app.application_id and m.module_code = e.module_code and m.status = true
  join druthion_test.application_interface ai
    on ai.application_id = app.application_id
   and ai.module_id = m.module_id
   and ai.interface_code = e.interface_code;

  if v_count <> 4 then
    raise exception 'FAIL: expected 4 MFIN prototype interfaces resolved by (application, module, code), found %.', v_count;
  end if;
  raise notice 'PASS  exactly 4 prototype interfaces resolve by (MFIN, module, code)';

  -- ============================================================ C. each tuple exactly once
  -- LEFT JOIN so a missing row still produces a group. 0 and >1 are distinct failures: one means
  -- the migration did not register a screen, the other means it duplicated one.
  for r in
    select e.module_code, e.interface_code, count(ai.interface_id) as n
    from tmp_mfin_expected e
    join druthion_test.application app on app.application_code = 'MFIN' and app.status = true
    join druthion_test.application_module m
      on m.application_id = app.application_id and m.module_code = e.module_code and m.status = true
    left join druthion_test.application_interface ai
      on ai.application_id = app.application_id
     and ai.module_id = m.module_id
     and ai.interface_code = e.interface_code
    group by e.module_code, e.interface_code
  loop
    if r.n = 0 then
      raise exception 'FAIL: % is missing under module % -- it was never registered.', r.interface_code, r.module_code;
    elsif r.n > 1 then
      raise exception 'FAIL: % appears % times under module % -- registration is not idempotent.', r.interface_code, r.n, r.module_code;
    end if;
  end loop;
  raise notice 'PASS  each expected (module, code) tuple resolves to exactly one row';

  -- ============================================================ D. route, component_key, interface_type
  -- Compared row by row against the mapping, never as a set: a set comparison of routes would
  -- still pass with MI_INVOICE carrying MI_PAYMENT's route and vice versa.
  select count(*), string_agg(format('%s: route=%s (expected %s), component_key=%s (expected %s), interface_type=%s (expected %s)',
                                     ai.interface_code, ai.route, e.route,
                                     ai.component_key, e.component_key,
                                     ai.interface_type, e.interface_type), '; ')
    into v_count, v_detail
  from tmp_mfin_expected e
  join druthion_test.application app on app.application_code = 'MFIN' and app.status = true
  join druthion_test.application_module m
    on m.application_id = app.application_id and m.module_code = e.module_code and m.status = true
  join druthion_test.application_interface ai
    on ai.application_id = app.application_id
   and ai.module_id = m.module_id
   and ai.interface_code = e.interface_code
  where ai.route is distinct from e.route
     or ai.component_key is distinct from e.component_key
     or ai.interface_type is distinct from e.interface_type;

  if v_count > 0 then
    raise exception 'FAIL: % prototype interface(s) carry a wrong route, component_key or interface_type: %', v_count, v_detail;
  end if;
  raise notice 'PASS  every prototype interface carries its own expected route, component_key and interface_type';

  -- ============================================================ E. active and navigable
  -- The frontend filters on both. A row failing either vanishes from the sidebar silently, which
  -- is the failure mode worth catching here rather than during a demo.
  select count(*), string_agg(format('%s (status=%s, is_navigable=%s)',
                                     ai.interface_code, ai.status, ai.is_navigable), ', ')
    into v_count, v_detail
  from tmp_mfin_expected e
  join druthion_test.application app on app.application_code = 'MFIN' and app.status = true
  join druthion_test.application_module m
    on m.application_id = app.application_id and m.module_code = e.module_code and m.status = true
  join druthion_test.application_interface ai
    on ai.application_id = app.application_id
   and ai.module_id = m.module_id
   and ai.interface_code = e.interface_code
  where ai.status is not true
     or ai.is_navigable is not true;

  if v_count > 0 then
    raise exception 'FAIL: % prototype interface(s) are inactive or not navigable: %', v_count, v_detail;
  end if;
  raise notice 'PASS  all four rows are active and navigable';

  -- ============================================================ F. Administration untouched
  select count(*) into v_count
  from druthion_test.application_interface ai
  join druthion_test.application app on app.application_id = ai.application_id
  where app.application_code = 'ROOT'
    and app.status = true
    and (ai.route is not null or ai.component_key is not null or ai.interface_type is not null);

  if v_count > 0 then
    raise exception 'FAIL: % non-MFIN interface(s) now carry route/component_key/interface_type. Administration was to be left alone.', v_count;
  end if;
  raise notice 'PASS  no Administration interface was modified';

  -- ============================================================ G. other routed MFIN interfaces
  -- NOTICE, not a failure: a legitimate fifth screen added later must not break this file. Still
  -- worth surfacing, because a routed row with no MFIN_COMPONENT_REGISTRY entry will not render.
  select count(*), string_agg(ai.interface_code, ', ') into v_count, v_detail
  from druthion_test.application_interface ai
  join druthion_test.application app on app.application_id = ai.application_id
  where app.application_code = 'MFIN'
    and app.status = true
    and (ai.route is not null or ai.component_key is not null)
    and ai.interface_code not in (select interface_code from tmp_mfin_expected);

  if v_count > 0 then
    raise notice 'NOTE  % MFIN interface(s) outside the prototype set carry route columns: %. Confirm each has a matching entry in MFIN_COMPONENT_REGISTRY, or it will not render.', v_count, v_detail;
  else
    raise notice 'PASS  no MFIN interface outside the prototype set carries route columns';
  end if;
end $$;

-- What is actually registered, resolved through the same tuple mapping, for the record.
select ai.interface_id, ai.interface_code, ai.interface_name, m.module_code,
       ai.interface_type, ai.route, ai.component_key, ai.is_navigable, ai.status
from tmp_mfin_expected e
join druthion_test.application app on app.application_code = 'MFIN' and app.status = true
join druthion_test.application_module m
  on m.application_id = app.application_id and m.module_code = e.module_code and m.status = true
join druthion_test.application_interface ai
  on ai.application_id = app.application_id
 and ai.module_id = m.module_id
 and ai.interface_code = e.interface_code
order by m.module_code, ai.interface_code;

do $$ begin raise notice '--- MFIN interface registration verified ---'; end $$;

rollback;

