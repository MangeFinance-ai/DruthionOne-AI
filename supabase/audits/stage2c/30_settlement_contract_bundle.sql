-- Stage 2C audit 30 -- THE WHOLE SETTLEMENT CONTRACT, IN ONE PASTE.
--
-- ============================================================================
-- WHY THIS FILE EXISTS
-- ============================================================================
-- The pack is one file per question because the Supabase SQL Editor returns only
-- the LAST result set of a script. That constraint made eight pastes necessary --
-- but it only forbids multiple RESULT SETS, not multiple ANSWERS. This returns
-- ONE row with ONE jsonb column carrying all of them.
--
-- It supersedes, for the settlement surface, files 02, 03, 04, 05, 06, 08, 17
-- and 18, plus the enum/domain probe (§11.4b of the Stage 2C record) that file
-- 02 cannot answer because `information_schema.columns.data_type` renders a
-- user-defined type as the literal string 'USER-DEFINED' and never names it.
--
-- ⚠️ It does NOT supersede file 14 (values present in data) -- and file 14
--    cannot answer the status question anyway: audit 15 says all four tables
--    hold 0 rows, so "values present" is the empty set. The vocabulary, if one
--    exists, is in `check_constraints` and `user_defined_types` below.
--
-- ⚠️ `allocated_amount` is NOT referenced anywhere in this file. Audit 13 proved
--    it does not exist; it was a fixture name that reached a design document.
--    Nothing here assumes any column -- every section reads the catalog.
--
-- HOW TO RUN
--   Supabase SQL Editor: paste the whole file, run, then click the single cell
--   and copy it. It is JSON; paste it back whole.
--
-- READ-ONLY. Creates nothing, writes nothing, locks nothing. ONE result set,
-- ONE row, ONE column.

with scope(table_name) as (
  values ('receipt'), ('receipt_allocation'), ('payment'), ('payment_allocation')
),
-- The tables an allocation or a parent points AT. Included because a create
-- contract cannot be written without knowing what its FKs demand.
neighbour(table_name) as (
  values ('ar_invoice'), ('ap_invoice'), ('customer'), ('vendor')
),
all_t(table_name) as (
  select table_name from scope union all select table_name from neighbour
),

columns_j as (
  select jsonb_object_agg(t, cols order by t) as j from (
    select c.table_name as t,
           jsonb_agg(jsonb_build_object(
             'pos',        c.ordinal_position,
             'column',     c.column_name,
             -- ⚠️ udt_name as well as data_type: 'USER-DEFINED' alone is useless.
             'type',       c.data_type,
             'udt',        c.udt_name,
             'precision',  case when c.numeric_precision is not null
                                then c.numeric_precision || ',' || coalesce(c.numeric_scale::text,'0') end,
             'maxlen',     c.character_maximum_length,
             'nullable',   c.is_nullable,
             'default',    c.column_default,
             'generated',  c.is_generated,
             'identity',   c.identity_generation
           ) order by c.ordinal_position) as cols
    from information_schema.columns c
    join all_t a on a.table_name = c.table_name
    where c.table_schema = 'druthion_test'
    group by c.table_name
  ) s
),

constraints_j as (
  select coalesce(jsonb_object_agg(t, cons order by t), '{}'::jsonb) as j from (
    select rel.relname as t,
           jsonb_agg(jsonb_build_object(
             'name',      con.conname,
             'type',      case con.contype
                            when 'p' then 'PRIMARY KEY' when 'f' then 'FOREIGN KEY'
                            when 'u' then 'UNIQUE'      when 'c' then 'CHECK'
                            when 'x' then 'EXCLUDE'     else con.contype::text end,
             'def',       pg_get_constraintdef(con.oid),
             'validated', con.convalidated
           ) order by con.contype, con.conname) as cons
    from pg_constraint con
    join pg_class rel on rel.oid = con.conrelid
    join pg_namespace n on n.oid = rel.relnamespace
    join all_t a on a.table_name = rel.relname
    where n.nspname = 'druthion_test'
    group by rel.relname
  ) s
),

-- FK actions spelled out. "Does DELETE act as unapply" is answered here.
foreign_keys_j as (
  select coalesce(jsonb_agg(x order by x->>'table', x->>'name'), '[]'::jsonb) as j from (
    select jsonb_build_object(
      'table',     rel.relname,
      'name',      con.conname,
      'columns',   (select jsonb_agg(att.attname order by k.ord)
                      from unnest(con.conkey) with ordinality k(attnum, ord)
                      join pg_attribute att on att.attrelid = con.conrelid and att.attnum = k.attnum),
      'references', fref.relname,
      'ref_columns', (select jsonb_agg(att.attname order by k.ord)
                      from unnest(con.confkey) with ordinality k(attnum, ord)
                      join pg_attribute att on att.attrelid = con.confrelid and att.attnum = k.attnum),
      'on_delete', case con.confdeltype when 'a' then 'NO ACTION' when 'r' then 'RESTRICT'
                     when 'c' then 'CASCADE' when 'n' then 'SET NULL' when 'd' then 'SET DEFAULT' end,
      'on_update', case con.confupdtype when 'a' then 'NO ACTION' when 'r' then 'RESTRICT'
                     when 'c' then 'CASCADE' when 'n' then 'SET NULL' when 'd' then 'SET DEFAULT' end
    ) as x
    from pg_constraint con
    join pg_class rel  on rel.oid  = con.conrelid
    join pg_class fref on fref.oid = con.confrelid
    join pg_namespace n on n.oid = rel.relnamespace
    join scope s on s.table_name = rel.relname
    where n.nspname = 'druthion_test' and con.contype = 'f'
  ) q
),

indexes_j as (
  select coalesce(jsonb_object_agg(t, idx order by t), '{}'::jsonb) as j from (
    select cl.relname as t,
           jsonb_agg(jsonb_build_object(
             'name',   ic.relname,
             'unique', i.indisunique,
             'primary',i.indisprimary,
             'def',    pg_get_indexdef(i.indexrelid)
           ) order by ic.relname) as idx
    from pg_index i
    join pg_class cl on cl.oid = i.indrelid
    join pg_class ic on ic.oid = i.indexrelid
    join pg_namespace n on n.oid = cl.relnamespace
    join all_t a on a.table_name = cl.relname
    where n.nspname = 'druthion_test'
    group by cl.relname
  ) s
),

-- ⚠️ F6. A trigger already maintaining balances would make the Stage 2C
--    recompute-cache design a competitor rather than the owner.
triggers_j as (
  select coalesce(jsonb_agg(x order by x->>'table', x->>'name'), '[]'::jsonb) as j from (
    select jsonb_build_object(
      'table', cl.relname,
      'name',  tg.tgname,
      'state', case when tg.tgenabled = 'D' then 'DISABLED' else 'enabled' end,
      'def',   pg_get_triggerdef(tg.oid)
    ) as x
    from pg_trigger tg
    join pg_class cl on cl.oid = tg.tgrelid
    join pg_namespace n on n.oid = cl.relnamespace
    join all_t a on a.table_name = cl.relname
    where n.nspname = 'druthion_test' and not tg.tgisinternal
  ) q
),

-- ⚠️ F6 again, the other half: a FUNCTION can write these tables without any
--    trigger on them -- pasted into the SQL Editor, left over from a tool.
--    Bodies are scanned, not just names.
functions_j as (
  select coalesce(jsonb_agg(x order by x->>'name'), '[]'::jsonb) as j from (
    select jsonb_build_object(
      'name',      p.proname,
      'args',      pg_get_function_identity_arguments(p.oid),
      'definer',   p.prosecdef,
      'owner',     pg_get_userbyid(p.proowner),
      'writes',    (select jsonb_agg(w) from unnest(array['receipt','receipt_allocation',
                                                          'payment','payment_allocation',
                                                          'paid_txn_amount','outstanding_txn_amount']) w
                     where pg_get_functiondef(p.oid) ilike '%' || w || '%'),
      'body',      pg_get_functiondef(p.oid)
    ) as x
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'druthion_test'
      and p.prokind = 'f'
      -- ⚠️ DELIBERATELY OVER-INCLUSIVE. A word-boundary match missed
      --    `fn_mfin_org_of_receipt_allocation` when this was first written,
      --    because the table name sits inside a longer identifier. An audit that
      --    silently drops a candidate is worse than one that lists a read-only
      --    resolver: the `writes` array above does the discrimination, and the
      --    body is right there to check. Measured on a throwaway database.
      and (pg_get_functiondef(p.oid) ilike '%receipt_allocation%'
        or pg_get_functiondef(p.oid) ilike '%payment_allocation%'
        or pg_get_functiondef(p.oid) ilike '%paid_txn_amount%'
        or pg_get_functiondef(p.oid) ilike '%outstanding_txn_amount%'
        or pg_get_functiondef(p.oid) ilike '%druthion_test.receipt%'
        or pg_get_functiondef(p.oid) ilike '%druthion_test.payment%')
  ) q
),

-- ⚠️ aclexplode(relacl), not information_schema.role_table_grants. The
--    information_schema view hides grants where no enabled role is grantor or
--    grantee -- exactly the third-party grant that would matter. A NULL relacl
--    means "owner defaults only", which is reported rather than skipped.
grants_j as (
  select coalesce(jsonb_object_agg(t, g order by t), '{}'::jsonb) as j from (
    select cl.relname as t,
           coalesce(
             (select jsonb_object_agg(grantee, privs)
                from (select coalesce(r.rolname,'PUBLIC') as grantee,
                             jsonb_agg(distinct a.privilege_type order by a.privilege_type) as privs
                        from aclexplode(cl.relacl) a
                        left join pg_roles r on r.oid = a.grantee
                       group by coalesce(r.rolname,'PUBLIC')) y),
             jsonb_build_object('(relacl is null)', 'owner defaults only -- no explicit grants')
           ) as g
    from pg_class cl
    join pg_namespace n on n.oid = cl.relnamespace
    join scope s on s.table_name = cl.relname
    where n.nspname = 'druthion_test'
  ) s
),

-- ⚠️ A policy existing is NOT the same as the role holding the table privilege.
--    Both are reported; PART 9 of the brief turns on not confusing them.
policies_j as (
  select coalesce(jsonb_agg(x order by x->>'table', x->>'name'), '[]'::jsonb) as j from (
    select jsonb_build_object(
      'table',      pol.tablename,
      'name',       pol.policyname,
      'command',    pol.cmd,
      'roles',      pol.roles::text,
      'permissive', pol.permissive,
      'using',      pol.qual,
      'with_check', pol.with_check
    ) as x
    from pg_policies pol
    join scope s on s.table_name = pol.tablename
    where pol.schemaname = 'druthion_test'
  ) q
),

rls_j as (
  select coalesce(jsonb_object_agg(cl.relname,
           jsonb_build_object('rls_enabled', cl.relrowsecurity,
                              'rls_forced',  cl.relforcerowsecurity)), '{}'::jsonb) as j
  from pg_class cl
  join pg_namespace n on n.oid = cl.relnamespace
  join scope s on s.table_name = cl.relname
  where n.nspname = 'druthion_test'
),

-- The §11.4b probe, folded in. Answers the status question that file 14 cannot.
udt_j as (
  select coalesce(jsonb_agg(x order by x->>'table', x->>'column'), '[]'::jsonb) as j from (
    select jsonb_build_object(
      'table',   c.table_name,
      'column',  c.column_name,
      'udt',     c.udt_name,
      'kind',    case t.typtype when 'e' then 'enum' when 'd' then 'domain'
                                when 'b' then 'base' when 'c' then 'composite' else t.typtype::text end,
      'allowed', coalesce(
                   (select jsonb_agg(e.enumlabel order by e.enumsortorder)
                      from pg_enum e where e.enumtypid = t.oid),
                   (select jsonb_agg(pg_get_constraintdef(dc.oid))
                      from pg_constraint dc where dc.contypid = t.oid))
    ) as x
    from information_schema.columns c
    join all_t a on a.table_name = c.table_name
    join pg_type t on t.typname = c.udt_name
    join pg_namespace tn on tn.oid = t.typnamespace
    where c.table_schema = 'druthion_test'
      and t.typtype in ('e','d')          -- enums and domains only; base types are boring
  ) q
),

-- Confirms audit 15 is still true at the moment this runs. A non-zero count
-- changes the constraint story completely: new NOT NULLs stop being free.
counts_j as (
  select coalesce(jsonb_object_agg(t, n order by t), '{}'::jsonb) as j from (
    select s.table_name as t,
           (xpath('/row/c/text()',
             query_to_xml(format('select count(*) as c from druthion_test.%I', s.table_name),
                          false, true, '')))[1]::text::bigint as n
    from scope s
    where to_regclass('druthion_test.' || quote_ident(s.table_name)) is not null
  ) q
)

select jsonb_pretty(jsonb_build_object(
  'audit',              '30_settlement_contract_bundle',
  'generated_at',       now(),
  'database',           current_database(),
  'server_version',     version(),
  'scope',              jsonb_build_array('receipt','receipt_allocation','payment','payment_allocation'),
  'neighbours_included',jsonb_build_array('ar_invoice','ap_invoice','customer','vendor'),
  'row_counts',         (select j from counts_j),
  'columns',            (select j from columns_j),
  'constraints',        (select j from constraints_j),
  'foreign_keys',       (select j from foreign_keys_j),
  'indexes',            (select j from indexes_j),
  'user_defined_types', (select j from udt_j),
  'triggers',           (select j from triggers_j),
  'functions_touching_settlement', (select j from functions_j),
  'table_grants',       (select j from grants_j),
  'rls',                (select j from rls_j),
  'policies',           (select j from policies_j)
)) as settlement_contract;
