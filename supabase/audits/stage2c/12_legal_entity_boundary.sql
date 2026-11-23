-- Stage 2C audit 12 -- section G. Can a legal-entity settlement boundary be
-- enforced at all?
--
-- Three possible answers, and the locked decision ("legal entity is a hard
-- settlement boundary") is only buildable under the first two:
--
--   STORED     -- payment/receipt carries legal_entity_id. Enforce equality directly.
--   DERIVABLE  -- exactly ONE immutable FK reaches a table carrying legal_entity_id.
--                 ⚠️ "Exactly one" is the whole test. Two candidate paths is not a
--                    derivation, it is a choice -- and a choice made in code is a
--                    rule nobody agreed to.
--   ABSENT     -- no boundary is expressible; this needs a schema decision from you.
--
-- READ-ONLY. ONE result set.
with le_columns as (
  select table_name, column_name, is_nullable
  from information_schema.columns
  where table_schema = 'druthion_test'
    and column_name in ('legal_entity_id', 'legalentity_id', 'entity_id')
),
fk_paths as (
  select src.relname as from_table, tgt.relname as to_table,
         (select string_agg(a.attname, ', ' order by k.ord)
            from unnest(con.conkey) with ordinality k(attnum, ord)
            join pg_attribute a on a.attrelid = con.conrelid and a.attnum = k.attnum) as via_column
  from pg_constraint con
  join pg_class src on src.oid = con.conrelid
  join pg_class tgt on tgt.oid = con.confrelid
  join pg_namespace n on n.oid = src.relnamespace
  where con.contype = 'f' and n.nspname = 'druthion_test'
    and src.relname in ('payment','receipt','payment_allocation','receipt_allocation')
)
select
  t.table_name,
  coalesce(lc.column_name, '(none)')                    as own_legal_entity_column,
  coalesce(lc.is_nullable, '-')                         as its_nullability,
  coalesce((select string_agg(f.to_table || ' via ' || f.via_column, ' | ' order by f.to_table)
              from fk_paths f where f.from_table = t.table_name), '(no outgoing FKs)')
                                                        as outgoing_fk_paths,
  coalesce((select count(*) from fk_paths f
              join le_columns l2 on l2.table_name = f.to_table
             where f.from_table = t.table_name), 0)     as fk_paths_reaching_a_legal_entity,
  case
    when lc.column_name is not null then 'STORED -- enforce equality directly'
    when (select count(*) from fk_paths f join le_columns l2 on l2.table_name = f.to_table
           where f.from_table = t.table_name) = 1 then 'DERIVABLE -- exactly one path'
    when (select count(*) from fk_paths f join le_columns l2 on l2.table_name = f.to_table
           where f.from_table = t.table_name) > 1 then
      '⚠️ AMBIGUOUS -- more than one path. NOT a derivation. Needs your decision'
    else '⚠️ ABSENT -- no legal-entity boundary is expressible today'
  end                                                   as verdict
from (values ('payment'),('receipt'),('payment_allocation'),('receipt_allocation')) t(table_name)
left join le_columns lc on lc.table_name = t.table_name
order by t.table_name;
