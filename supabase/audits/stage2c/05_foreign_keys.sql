-- Stage 2C audit 05 -- foreign keys resolved to their targets.
--
-- ⚠️ THE LEGAL-ENTITY QUESTION LIVES HERE (section G). If `payment`/`receipt`
--    carry no legal_entity_id of their own, the only defensible alternative is
--    an UNAMBIGUOUS derivation through an immutable FK -- and "unambiguous"
--    means exactly one path, to a table that itself carries legal_entity_id
--    NOT NULL. Anything requiring a choice between two paths is not a boundary.
--
-- READ-ONLY. ONE result set.
select
  src.relname                                   as from_table,
  con.conname                                   as fk_name,
  (select string_agg(a.attname, ', ' order by k.ord)
     from unnest(con.conkey) with ordinality k(attnum, ord)
     join pg_attribute a on a.attrelid = con.conrelid and a.attnum = k.attnum)
                                                as from_columns,
  tgt.relname                                   as to_table,
  (select string_agg(a.attname, ', ' order by k.ord)
     from unnest(con.confkey) with ordinality k(attnum, ord)
     join pg_attribute a on a.attrelid = con.confrelid and a.attnum = k.attnum)
                                                as to_columns,
  case con.confupdtype when 'a' then 'NO ACTION' when 'r' then 'RESTRICT'
       when 'c' then 'CASCADE' when 'n' then 'SET NULL' when 'd' then 'SET DEFAULT'
       else con.confupdtype::text end           as on_update,
  case con.confdeltype when 'a' then 'NO ACTION' when 'r' then 'RESTRICT'
       when 'c' then 'CASCADE' when 'n' then 'SET NULL' when 'd' then 'SET DEFAULT'
       else con.confdeltype::text end           as on_delete
from pg_constraint con
join pg_class src on src.oid = con.conrelid
join pg_class tgt on tgt.oid = con.confrelid
join pg_namespace n on n.oid = src.relnamespace
where con.contype = 'f'
  and n.nspname = 'druthion_test'
  and src.relname in (
    'payment','payment_allocation','receipt','receipt_allocation',
    'ar_invoice','ap_invoice')
order by src.relname, con.conname;
