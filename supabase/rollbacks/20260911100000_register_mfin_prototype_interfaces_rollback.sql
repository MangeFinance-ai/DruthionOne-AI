-- Rollback for 20260911100000_register_mfin_prototype_interfaces.sql
--
-- Removes ONLY the four MFIN prototype interfaces and the grants/assignments pointing at them.
--
-- IDENTITY OF A PROTOTYPE ROW
-- Identical to the migration's: `interface_code` is NOT known to be unique, so a prototype row is
-- resolved by the full tuple and never by code alone --
--
--     MFIN application  +  expected module_code  +  expected interface_code
--
-- Concretely, exactly these four and nothing else:
--     MFIN + MIN00001  + MI_INVOICE
--     MFIN + MIN00001  + MI_PAYMENT
--     MFIN + MOUT00001 + MO_INVOICE
--     MFIN + MOUT00001 + MO_PAYMENT
--
-- A row carrying one of these codes under any other module, or under any other application, is
-- not collected and not touched. Module ids are resolved from module_code, never hardcoded.
--
-- MODULE IDENTITY MUST BE UNAMBIGUOUS BEFORE ANYTHING IS COLLECTED
-- application_interface carries application_id and module_id as separate foreign keys with no
-- verified composite key tying them together, so "the MFIN module whose code is MIN00001" is only
-- a safe way to name a module while exactly one such module exists. If MFIN carried two modules
-- with that code -- an inactive original and its replacement, say -- the collection query would
-- resolve rows under both and the deletes below would take out a module row the prototype never
-- created. The preflight therefore refuses on any duplicate module_code under MFIN, and on more
-- than one MFIN application, before the collection table is built. Status is deliberately NOT
-- filtered there: a prototype interface under a module that has since been deactivated still
-- needs rolling back.
--
-- CARDINALITY IS CHECKED PER TUPLE, NOT IN TOTAL
-- (application_id, module_id, interface_code) has no verified UNIQUE constraint, so an expected
-- tuple can resolve to more than one row. A total-count guard cannot catch that: two MI_INVOICE
-- rows, no MI_PAYMENT row, one MO_INVOICE and one MO_PAYMENT also totals four, and a total guard
-- would wave through the deletion of both MI_INVOICE rows. Each tuple is therefore validated on
-- its own: 0 rows is nothing to remove, 1 row is safe to remove, more than 1 aborts the whole
-- rollback before any delete runs. Duplicates are never resolved automatically -- which of them
-- is the real one is not this file's call.
--
-- Deletes in dependency order -- assignments, then grants, then the interfaces -- rather than
-- relying on cascade behaviour that has not been verified on these tables. Removing grants and
-- user_role rows that point at these four is correct: they reference rows about to stop existing.

begin;

create temporary table tmp_mfin_expected (
  module_code    text not null,
  interface_code text not null,
  primary key (module_code, interface_code)
) on commit drop;

insert into tmp_mfin_expected values
  ('MIN00001',  'MI_INVOICE'),
  ('MIN00001',  'MI_PAYMENT'),
  ('MOUT00001', 'MO_INVOICE'),
  ('MOUT00001', 'MO_PAYMENT');

-- ---------------------------------------------------------------- identity preflight
-- Runs before the collection table exists, so a failure here deletes nothing and collects
-- nothing. Zero is permitted throughout -- no MFIN application, or no module with an expected
-- code, simply means there is nothing of ours left to remove. Only ambiguity is refused.
do $$
declare
  v_app_count int;
  v_app_id bigint;
  v_module_code text;
  v_module_count int;
begin
  select count(*) into v_app_count
  from admin.application
  where application_code = 'MFIN';

  if v_app_count > 1 then
    raise exception 'Found % applications with application_code MFIN -- module and interface identity is ambiguous. Nothing was deleted.', v_app_count;
  end if;

  select application_id into v_app_id
  from admin.application
  where application_code = 'MFIN';

  if v_app_id is null then
    raise notice 'No MFIN application exists -- nothing to roll back.';
    return;
  end if;

  for v_module_code in
    select distinct module_code from tmp_mfin_expected order by module_code
  loop
    select count(*) into v_module_count
    from admin.application_module m
    where m.application_id = v_app_id
      and m.module_code = v_module_code;

    if v_module_count > 1 then
      raise exception 'MFIN carries % modules with module_code % -- cannot tell which one holds the prototype interfaces. Resolve this by hand. Nothing was deleted.', v_module_count, v_module_code;
    end if;
  end loop;

  raise notice 'Identity preflight passed: MFIN application_id=%, no duplicate module_code under it.', v_app_id;
end $$;

create temporary table tmp_mfin_prototype_interfaces on commit drop as
select ai.interface_id, ai.interface_code, m.module_id, m.module_code
from tmp_mfin_expected e
join admin.application app
  on app.application_code = 'MFIN'
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = e.module_code
join admin.application_interface ai
  on ai.application_id = app.application_id
 and ai.module_id = m.module_id
 and ai.interface_code = e.interface_code;

do $$
declare
  v_count int;
  v_dupes text;
  v_dupe_count int;
  r record;
begin
  -- ---------------------------------------------------------------- per-tuple cardinality
  -- Asserted before anything is deleted. LEFT JOIN from the expected list so a tuple that
  -- resolved to zero rows still forms a group and is simply skipped by the count below.
  select count(*), string_agg(format('%s under module %s resolves to %s rows (interface_ids %s)',
                                     d.interface_code, d.module_code, d.n, d.ids), '; ')
    into v_dupe_count, v_dupes
  from (
    select e.module_code,
           e.interface_code,
           count(t.interface_id) as n,
           string_agg(t.interface_id::text, ',' order by t.interface_id) as ids
    from tmp_mfin_expected e
    left join tmp_mfin_prototype_interfaces t
      on t.module_code = e.module_code
     and t.interface_code = e.interface_code
    group by e.module_code, e.interface_code
    having count(t.interface_id) > 1
  ) d;

  if v_dupe_count > 0 then
    raise exception 'Refusing to roll back: % expected tuple(s) resolve to more than one interface row: %. Resolve these by hand. Nothing was deleted.', v_dupe_count, v_dupes;
  end if;

  select count(*) into v_count from tmp_mfin_prototype_interfaces;
  raise notice 'Rolling back % MFIN prototype interface(s).', v_count;
  for r in select interface_id, interface_code, module_code from tmp_mfin_prototype_interfaces order by module_code, interface_code loop
    raise notice '  removing interface_id=% code=% module=%', r.interface_id, r.interface_code, r.module_code;
  end loop;

  -- Belt and braces on top of the per-tuple check above: four expected tuples, at most one row
  -- each, so more than four collected rows means the collection query itself is wrong.
  if v_count > 4 then
    raise exception 'Resolved % prototype interfaces but at most 4 are expected -- refusing to delete. Inspect admin.application_interface by hand.', v_count;
  end if;
end $$;

delete from admin.user_role
where interface_id in (select interface_id from tmp_mfin_prototype_interfaces);

delete from admin.role_interface_privilege
where interface_id in (select interface_id from tmp_mfin_prototype_interfaces);

delete from admin.application_interface
where interface_id in (select interface_id from tmp_mfin_prototype_interfaces);

commit;

notify pgrst, 'reload schema';