-- Druthion One -- MFIN currency code foundation: character(1) -> character(3).
--
-- ============================================================================
-- WHAT THIS CHANGES
-- ============================================================================
--   mfin.currency.currency_code (PRIMARY KEY)  and the 17 columns that reference it:
--
--     accounting_book.functional_currency_code     legal_entity.functional_currency_code
--     ap_invoice.functional_currency_code          legal_entity_currency.currency_code
--     ap_invoice.transaction_currency_code         payment.functional_currency_code
--     ar_invoice.functional_currency_code          payment.transaction_currency_code
--     ar_invoice.transaction_currency_code         project.billing_currency_code
--     customer.default_currency_code               project_vendor.cost_currency_code
--     journal_entry.functional_currency_code       receipt.functional_currency_code
--     journal_entry.transaction_currency_code      receipt.transaction_currency_code
--     vendor.default_currency_code
--
--   all from character(1) to character(3). Nothing else. No row is written.
--
-- ============================================================================
-- WHY
-- ============================================================================
--   Live evidence (2026-09-23): the parent and all 17 referencing columns are
--   character(1). Unqualified `character` in PostgreSQL IS character(1). The repository's
--   intended model is a three-character ISO-4217 code everywhere:
--     * 20260923100000_mfin_oob_foundation.sql asserts currency.currency_code is
--       character(3) before it builds legal_entity_currency, and records that the draft's
--       "currency_code character NOT NULL" was a defect ("every insert of 'USD' would have
--       been rejected as too long");
--     * seeds/006_mfin_foundation_seed.sql: v_currency_code char(3) := 'USD', "ISO-4217,
--       three characters"; docs/SEED-DATA-BOOTSTRAP.md: "the column is character(3)";
--     * the live-derived settlement fixture records receipt/payment currency as char(3);
--     * the frontend formats every code with Intl.NumberFormat style 'currency' (ISO-4217)
--       and falls back to 'USD'.
--   With character(1) no real currency can be stored, so every finance write that carries a
--   currency (legal entity, invoice, settlement, project, customer / vendor defaults) fails.
--
-- ============================================================================
-- HOW -- one transaction, no window
-- ============================================================================
--   0. Preflight on the EXACT baseline (refuses and changes nothing otherwise):
--        * session_replication_role = origin (foreign keys actually enforced);
--        * the 13 tables exist, are plain tables (no partitioning / inheritance);
--        * the parent and every one of the 17 columns is character(1), not generated,
--          not identity; the parent key is exactly PRIMARY KEY (currency_code);
--        * EXACTLY 17 foreign keys in the database reference mfin.currency, one per listed
--          column, each single-column onto currency_code; no other constraint on those
--          columns references anything else;
--        * nothing depends on these columns except their own constraints, indexes and
--          defaults (a view, rule, policy, trigger definition or SQL-body function would
--          make ALTER TYPE fail half-way or change its meaning -- refused up front);
--        * every RI trigger of the 17 foreign keys is enabled.
--      Then ACCESS EXCLUSIVE locks on all 13 tables (fixed order), and ONLY THEN the data
--      checks, so no writer can change what was checked:
--        * mfin.currency holds no row (a one-character "code" is not a currency);
--        * every one of the 17 columns is NULL in every row (with an empty parent no
--          non-NULL value can be legitimate).
--   1. Every foreign key is captured verbatim (pg_get_constraintdef: ON DELETE / ON UPDATE,
--      MATCH, DEFERRABLE / INITIALLY, NOT VALID), with its comment; column facts (NOT NULL,
--      default, collation, statistics target, column ACL, comment), the other constraints
--      and the indexes on these columns are captured too.
--   2. The 17 foreign keys are dropped, the 18 columns are altered (collation kept
--      explicitly), and the 17 foreign keys are re-added with their exact captured
--      definitions and names. All of it under the locks taken in step 0: no other session
--      can read or write any of these tables until COMMIT, so integrity cannot escape.
--      Re-adding a validated FK re-validates it; a NOT VALID one stays NOT VALID.
--   3. Postconditions: the full capture, re-taken, is identical to the baseline except the
--      column type, which is character(3) on all 18 columns.
--
-- NOT DONE HERE: seeding any currency (a separate, operator-owned decision: seeds/006 or
-- an ISO list with a real administrator as created_by). WFO-10 still needs an ACTIVE row.
--
-- Rollback: supabase/rollbacks/20260930195000_mfin_currency_code_foundation_rollback.sql
-- Verify:   supabase/probes/mfin_currency_code_foundation_verify.sql
-- Preflight (read-only, live): supabase/probes/mfin_currency_code_live_preflight.sql

begin;

set local lock_timeout = '10s';
-- Every name below is schema-qualified; pg_get_constraintdef qualifies mfin.currency.
set local search_path = pg_catalog, pg_temp;

-- The 18 columns, parent first.
create temp table mfin_ccy_target (ord int primary key, tbl text not null, col text not null) on commit drop;
insert into mfin_ccy_target values
  (0, 'currency', 'currency_code'),
  (1, 'accounting_book', 'functional_currency_code'),
  (2, 'ap_invoice', 'functional_currency_code'), (3, 'ap_invoice', 'transaction_currency_code'),
  (4, 'ar_invoice', 'functional_currency_code'), (5, 'ar_invoice', 'transaction_currency_code'),
  (6, 'customer', 'default_currency_code'),
  (7, 'journal_entry', 'functional_currency_code'), (8, 'journal_entry', 'transaction_currency_code'),
  (9, 'legal_entity', 'functional_currency_code'),
  (10, 'legal_entity_currency', 'currency_code'),
  (11, 'payment', 'functional_currency_code'), (12, 'payment', 'transaction_currency_code'),
  (13, 'project', 'billing_currency_code'),
  (14, 'project_vendor', 'cost_currency_code'),
  (15, 'receipt', 'functional_currency_code'), (16, 'receipt', 'transaction_currency_code'),
  (17, 'vendor', 'default_currency_code');

-- Everything about these 18 columns that must survive, as (kind, key, value) rows.
-- 'type' rows are the only ones allowed to differ between baseline and result.
create function pg_temp.mfin_ccy_capture() returns table (kind text, key text, val text)
language sql stable as $$
  with t as (
    select x.ord, x.tbl, x.col, c.oid as relid, a.attnum, a.attnotnull, a.attcollation, a.atttypid, a.atttypmod,
           a.attacl, coalesce(a.attstattarget::int, -1) as stattarget
    from pg_temp.mfin_ccy_target x
    join pg_class c on c.relnamespace = 'mfin'::regnamespace and c.relname = x.tbl
    join pg_attribute a on a.attrelid = c.oid and a.attname = x.col and not a.attisdropped
  )
  select 'type', t.tbl || '.' || t.col, format_type(t.atttypid, t.atttypmod) from t
  union all
  select 'column', t.tbl || '.' || t.col,
         concat_ws(' | ', 'notnull=' || t.attnotnull,
                   'default=' || coalesce((select pg_get_expr(d.adbin, d.adrelid) from pg_attrdef d where d.adrelid = t.relid and d.adnum = t.attnum), '<none>'),
                   'collation=' || coalesce((select n.nspname || '.' || co.collname from pg_collation co join pg_namespace n on n.oid = co.collnamespace where co.oid = t.attcollation), '<none>'),
                   'stattarget=' || t.stattarget,
                   'acl=' || coalesce(t.attacl::text, '<none>'),
                   'comment=' || coalesce(col_description(t.relid, t.attnum), '<none>'))
  from t
  union all
  -- every constraint touching one of the 18 columns: the 17 FKs, the PK, UNIQUE / CHECK
  select 'constraint', con.conname || ' ON ' || con.conrelid::regclass::text,
         concat_ws(' | ', con.contype::text, pg_get_constraintdef(con.oid), 'validated=' || con.convalidated,
                   'deferrable=' || con.condeferrable, 'deferred=' || con.condeferred,
                   'del=' || con.confdeltype::text, 'upd=' || con.confupdtype::text, 'match=' || con.confmatchtype::text,
                   'confrel=' || coalesce(con.confrelid::regclass::text, '-'),
                   'comment=' || coalesce(obj_description(con.oid, 'pg_constraint'), '<none>'))
  from pg_constraint con
  where exists (select 1 from t where t.relid = con.conrelid and t.attnum = any (con.conkey))
     or (con.contype = 'f' and con.confrelid = (select relid from t where t.ord = 0))
  union all
  -- every index touching one of the 18 columns (in key, INCLUDE or predicate / expression)
  select 'index', i.indexrelid::regclass::text,
         pg_get_indexdef(i.indexrelid) || ' | valid=' || i.indisvalid || ' | comment=' || coalesce(obj_description(i.indexrelid, 'pg_class'), '<none>')
  from pg_index i
  where exists (select 1 from t where t.relid = i.indrelid
                  and (t.attnum = any (i.indkey::int2[])
                       or exists (select 1 from pg_depend dp where dp.classid = 'pg_class'::regclass and dp.objid = i.indexrelid
                                    and dp.refobjid = t.relid and dp.refobjsubid = t.attnum)))
  union all
  -- the RI triggers behind every FK onto mfin.currency: function, timing and enabled state
  -- (trigger names embed OIDs and are regenerated by design, so they are not compared)
  select 'ri-trigger', con.conname || ' ON ' || con.conrelid::regclass::text,
         (select string_agg(tg.tgrelid::regclass::text || ':' || p.proname || ':' || tg.tgtype || ':' || tg.tgenabled::text || ':' || tg.tgdeferrable || ':' || tg.tginitdeferred,
                            ', ' order by tg.tgrelid::regclass::text, p.proname, tg.tgtype)
            from pg_trigger tg join pg_proc p on p.oid = tg.tgfoid where tg.tgconstraint = con.oid)
  from pg_constraint con
  where con.contype = 'f' and con.confrelid = (select relid from t where t.ord = 0)
  union all
  select 'table-acl', c.relname, coalesce(c.relacl::text, '<none>') || ' | rls=' || c.relrowsecurity || '/' || c.relforcerowsecurity
  from pg_class c where c.relnamespace = 'mfin'::regnamespace and c.relname in (select tbl from pg_temp.mfin_ccy_target)
$$;

-- ============================================================================
-- PART 0 -- Preflight, locks, data checks, baseline capture.
-- ============================================================================
do $$
declare
  r      record;
  v_n    bigint;
  v_list text;
  v_currency oid := to_regclass('mfin.currency');
begin
  if current_setting('session_replication_role') <> 'origin' then
    raise exception 'session_replication_role is %, not origin: foreign keys would not be enforced. Nothing was changed.',
      current_setting('session_replication_role');
  end if;

  -- 0.1 Tables.
  select string_agg(distinct x.tbl, ', ') into v_list from pg_temp.mfin_ccy_target x
  where to_regclass('mfin.' || quote_ident(x.tbl)) is null;
  if v_list is not null then
    raise exception 'mfin table(s) missing: %. Nothing was changed.', v_list;
  end if;
  select string_agg(distinct c.relname, ', ') into v_list
  from pg_temp.mfin_ccy_target x join pg_class c on c.oid = to_regclass('mfin.' || quote_ident(x.tbl))
  where c.relkind <> 'r' or c.relispartition
     or exists (select 1 from pg_inherits i where i.inhrelid = c.oid or i.inhparent = c.oid);
  if v_list is not null then
    raise exception 'Unexpected table kind (partitioned / partition / inheritance) for: %. Nothing was changed.', v_list;
  end if;

  -- 0.2 Lifecycle: already applied?
  if exists (select 1 from pg_attribute where attrelid = v_currency and attname = 'currency_code'
             and atttypid = 'bpchar'::regtype and atttypmod = 3 + 4) then
    raise exception 'mfin.currency.currency_code is already character(3): this migration is already applied. Nothing was changed.';
  end if;

  -- 0.3 Every column: exists, character(1), plain.
  select string_agg(x.tbl || '.' || x.col || '=' || coalesce(format_type(a.atttypid, a.atttypmod), 'MISSING')
                    || case when a.attgenerated <> '' then ' generated' else '' end
                    || case when a.attidentity <> '' then ' identity' else '' end, ', ' order by x.ord)
    into v_list
  from pg_temp.mfin_ccy_target x
  left join pg_attribute a on a.attrelid = to_regclass('mfin.' || quote_ident(x.tbl)) and a.attname = x.col and not a.attisdropped
  where a.attnum is null or a.atttypid <> 'bpchar'::regtype or a.atttypmod <> 1 + 4 or a.attgenerated <> '' or a.attidentity <> '';
  if v_list is not null then
    raise exception 'Baseline mismatch -- expected every column to be character(1): %. Nothing was changed.', v_list;
  end if;

  -- 0.4 Parent key.
  if (select count(*) from pg_constraint where conrelid = v_currency and contype in ('p', 'u')) <> 1
     or not exists (select 1 from pg_constraint where conrelid = v_currency and contype = 'p'
                    and pg_get_constraintdef(oid) = 'PRIMARY KEY (currency_code)') then
    raise exception 'Baseline mismatch -- mfin.currency must have exactly one key: PRIMARY KEY (currency_code). Found: %. Nothing was changed.',
      coalesce((select string_agg(conname || ' ' || pg_get_constraintdef(oid), '; ') from pg_constraint where conrelid = v_currency and contype in ('p','u')), 'none');
  end if;

  -- 0.5 Exactly the 17 foreign keys, one per column, single-column onto currency_code.
  select count(*) into v_n from pg_constraint where contype = 'f' and confrelid = v_currency;
  if v_n <> 17 then
    raise exception 'Baseline mismatch -- expected exactly 17 foreign keys referencing mfin.currency, found %: %. Nothing was changed.', v_n,
      (select string_agg(conrelid::regclass::text || '.' || conname, ', ' order by 1) from pg_constraint where contype = 'f' and confrelid = v_currency);
  end if;
  select string_agg(x.tbl || '.' || x.col, ', ' order by x.ord) into v_list
  from pg_temp.mfin_ccy_target x
  where x.ord > 0 and 1 <> (
    select count(*) from pg_constraint con
    join pg_attribute a on a.attrelid = con.conrelid and a.attname = x.col
    where con.contype = 'f' and con.confrelid = v_currency and con.conrelid = to_regclass('mfin.' || quote_ident(x.tbl))
      and con.conkey = array[a.attnum]::int2[]
      and con.confkey = array[(select attnum from pg_attribute where attrelid = v_currency and attname = 'currency_code')]::int2[]);
  if v_list is not null then
    raise exception 'Baseline mismatch -- these columns do not carry exactly one single-column FK onto mfin.currency(currency_code): %. Nothing was changed.', v_list;
  end if;
  select string_agg(con.conrelid::regclass::text || '.' || con.conname, ', ') into v_list
  from pg_constraint con join pg_temp.mfin_ccy_target x on con.conrelid = to_regclass('mfin.' || quote_ident(x.tbl))
  join pg_attribute a on a.attrelid = con.conrelid and a.attname = x.col and a.attnum = any (con.conkey)
  where con.contype = 'f' and con.confrelid <> v_currency;
  if v_list is not null then
    raise exception 'A currency column also takes part in another foreign key: %. Nothing was changed.', v_list;
  end if;
  select string_agg(con.conrelid::regclass::text || '.' || con.conname, ', ') into v_list
  from pg_constraint con join pg_temp.mfin_ccy_target x on con.confrelid = to_regclass('mfin.' || quote_ident(x.tbl)) and x.ord > 0
  join pg_attribute a on a.attrelid = con.confrelid and a.attname = x.col and a.attnum = any (con.confkey)
  where con.contype = 'f';
  if v_list is not null then
    raise exception 'A foreign key references one of the child currency columns: %. Nothing was changed.', v_list;
  end if;

  -- 0.6 Nothing but own constraints, indexes and defaults may depend on the columns.
  select string_agg(distinct pg_describe_object(d.classid, d.objid, d.objsubid) || ' -> ' || x.tbl || '.' || x.col, '; ') into v_list
  from pg_temp.mfin_ccy_target x
  join pg_attribute a on a.attrelid = to_regclass('mfin.' || quote_ident(x.tbl)) and a.attname = x.col
  join pg_depend d on d.refclassid = 'pg_class'::regclass and d.refobjid = a.attrelid and d.refobjsubid = a.attnum
  where d.deptype in ('n', 'a')
    and not (d.classid = 'pg_constraint'::regclass)
    and not (d.classid = 'pg_class'::regclass and exists (select 1 from pg_class ic where ic.oid = d.objid and ic.relkind in ('i', 'I')))
    and not (d.classid = 'pg_attrdef'::regclass and exists (select 1 from pg_attrdef ad where ad.oid = d.objid and ad.adrelid = a.attrelid and ad.adnum = a.attnum));
  if v_list is not null then
    raise exception 'Objects depend on the currency columns and would block or change under ALTER TYPE: %. Nothing was changed.', v_list;
  end if;

  -- 0.7 RI triggers enabled.
  select string_agg(con.conrelid::regclass::text || '.' || con.conname || '[' || tg.tgenabled::text || ']', ', ') into v_list
  from pg_constraint con join pg_trigger tg on tg.tgconstraint = con.oid
  where con.contype = 'f' and con.confrelid = v_currency and tg.tgenabled <> 'O';
  if v_list is not null then
    raise exception 'RI trigger(s) of a currency FK are not enabled (ALTER TABLE ... DISABLE TRIGGER): %. Nothing was changed.', v_list;
  end if;

  -- 0.8 Locks: parent first, then the children in a fixed order.
  for r in select distinct x.tbl, (x.tbl <> 'currency') as child from pg_temp.mfin_ccy_target x order by 2, 1 loop
    execute format('lock table mfin.%I in access exclusive mode', r.tbl);
  end loop;

  -- 0.9 Data, under the locks.
  execute 'select count(*) from mfin.currency' into v_n;
  if v_n <> 0 then
    raise exception 'mfin.currency holds % row(s) whose code is one character: not an ISO-4217 currency, and not something to pad silently. Inspect them first. Nothing was changed.', v_n;
  end if;
  v_list := null;
  for r in select x.tbl, x.col from pg_temp.mfin_ccy_target x where x.ord > 0 order by x.ord loop
    execute format('select count(*) from mfin.%I where %I is not null', r.tbl, r.col) into v_n;
    if v_n <> 0 then
      v_list := concat_ws(', ', v_list, r.tbl || '.' || r.col || '=' || v_n);
    end if;
  end loop;
  if v_list is not null then
    raise exception 'Non-NULL currency values exist while mfin.currency is empty (orphans -- the FKs were bypassed or created NOT VALID): %. Inspect them first. Nothing was changed.', v_list;
  end if;
end $$;

create temp table mfin_ccy_baseline on commit drop as select * from pg_temp.mfin_ccy_capture();
create temp table mfin_ccy_fk on commit drop as
  select con.conrelid::regclass::text as rel, con.conname, pg_get_constraintdef(con.oid) as def,
         obj_description(con.oid, 'pg_constraint') as cmt
  from pg_constraint con where con.contype = 'f' and con.confrelid = 'mfin.currency'::regclass;
create temp table mfin_ccy_cols on commit drop as
  select x.ord, x.tbl, x.col, quote_ident(n.nspname) || '.' || quote_ident(co.collname) as coll,
         coalesce(a.attstattarget::int, -1) as stattarget
  from pg_temp.mfin_ccy_target x
  join pg_attribute a on a.attrelid = to_regclass('mfin.' || quote_ident(x.tbl)) and a.attname = x.col
  join pg_collation co on co.oid = a.attcollation join pg_namespace n on n.oid = co.collnamespace;

-- ============================================================================
-- PART 1 -- Drop the 17 FKs, widen the 18 columns, re-add the 17 FKs verbatim.
-- ============================================================================
do $$
declare
  r record;
begin
  if (select count(*) from pg_temp.mfin_ccy_fk) <> 17 then
    raise exception 'Internal: expected 17 captured foreign keys.';
  end if;
  for r in select * from pg_temp.mfin_ccy_fk order by rel, conname loop
    execute format('alter table %s drop constraint %I', r.rel, r.conname);
  end loop;

  execute format('alter table mfin.currency alter column currency_code type character(3) collate %s',
                 (select coll from pg_temp.mfin_ccy_cols where ord = 0));
  for r in select tbl, string_agg(format('alter column %I type character(3) collate %s', col, coll), ', ' order by ord) as alters
           from pg_temp.mfin_ccy_cols where ord > 0 group by tbl order by tbl loop
    execute format('alter table mfin.%I %s', r.tbl, r.alters);
  end loop;
  -- ALTER TYPE resets a column's statistics target on some versions; put back what was there.
  for r in select * from pg_temp.mfin_ccy_cols order by ord loop
    if coalesce((select attstattarget::int from pg_attribute where attrelid = to_regclass('mfin.' || quote_ident(r.tbl)) and attname = r.col), -1) <> r.stattarget then
      execute format('alter table mfin.%I alter column %I set statistics %s', r.tbl, r.col, r.stattarget);
    end if;
  end loop;

  for r in select * from pg_temp.mfin_ccy_fk order by rel, conname loop
    execute format('alter table %s add constraint %I %s', r.rel, r.conname, r.def);
    if r.cmt is not null then
      execute format('comment on constraint %I on %s is %L', r.conname, r.rel, r.cmt);
    end if;
  end loop;
end $$;

-- ============================================================================
-- PART 2 -- Postconditions.
-- ============================================================================
do $$
declare
  v_list text;
begin
  select string_agg(key || '=' || val, ', ') into v_list from pg_temp.mfin_ccy_capture() where kind = 'type' and val <> 'character(3)';
  if v_list is not null or (select count(*) from pg_temp.mfin_ccy_capture() where kind = 'type') <> 18 then
    raise exception 'POST-CONDITION FAILED: not every currency column is character(3): %', coalesce(v_list, 'count mismatch');
  end if;
  select string_agg(coalesce(b.kind, a.kind) || ' ' || coalesce(b.key, a.key) || ': [' || coalesce(b.val, '<absent>') || '] -> [' || coalesce(a.val, '<absent>') || ']', E'\n')
    into v_list
  from (select * from pg_temp.mfin_ccy_baseline where kind <> 'type') b
  full join (select * from pg_temp.mfin_ccy_capture() where kind <> 'type') a on a.kind = b.kind and a.key = b.key
  where a.val is distinct from b.val;
  if v_list is not null then
    raise exception E'POST-CONDITION FAILED: catalog differs from the baseline beyond the column type:\n%', v_list;
  end if;
  if (select count(*) from pg_constraint where contype = 'f' and confrelid = 'mfin.currency'::regclass) <> 17 then
    raise exception 'POST-CONDITION FAILED: expected 17 foreign keys onto mfin.currency.';
  end if;
end $$;

drop function pg_temp.mfin_ccy_capture();

notify pgrst, 'reload schema';

commit;
