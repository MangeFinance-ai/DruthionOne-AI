-- Stage 2A — live schema audit for the eight MFIN transaction tables.
--
-- ============================================================================
-- WHAT THIS IS AND WHY IT EXISTS
-- ============================================================================
-- READ-ONLY. It creates nothing, changes nothing, and touches no row of data.
-- Every statement reads a system catalog.
--
-- It exists because the RLS for these eight tables cannot be designed from this
-- repository. Stage 1 taught that lesson twice: `vendor` has no `billing_email`
-- (asking for it would have emptied the whole Vendor list), and `code_list` has
-- no `organization_id` (scoping values through it would have shown every
-- tenant's code values to every other tenant). Both were caught only because
-- somebody read the live columns instead of the plausible ones.
--
-- ⚠️ THE STAKES ARE HIGHER HERE. Master data is configuration; these tables are
--    money. A wrong ownership path on `payment_allocation` does not render an
--    empty grid — it lets one tenant's payment settle another tenant's invoice.
--
-- HOW TO RUN
--   psql "<session pooler connection string>" -f stage2a_transaction_schema_audit.sql
--
-- Paste the whole output back. Sections 1-7 are what the Stage 2A migration
-- will be written from; section 8 is the question the design is blocked on.

\pset pager off
\pset format aligned

\echo '════════ 1. DO THE EIGHT TABLES EXIST, AND WHAT IS THEIR RLS STATE? ════════'
-- ⚠️ `rowsecurity` true with zero policies is the audited Stage 1 state: readable
--    by nobody, which is what keeps these screens honestly "not connected".
select c.relname                                    as table_name,
       c.relrowsecurity                             as rls_enabled,
       c.relforcerowsecurity                        as rls_forced,
       (select count(*) from pg_policies p
         where p.schemaname = 'druthion_test' and p.tablename = c.relname) as policies
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                    'payment','payment_allocation','receipt','receipt_allocation')
order by c.relname;

\echo ''
\echo '════════ 2. EVERY COLUMN, IN ORDER, WITH TYPE AND NULLABILITY ══════════════'
-- ⚠️ THE PRIMARY DELIVERABLE. One unknown name rejects a whole PostgREST query,
--    so the Stage 2A gateway will name only columns that appear here.
select table_name, ordinal_position as pos, column_name, data_type,
       is_nullable, column_default
from information_schema.columns
where table_schema = 'druthion_test'
  and table_name in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                     'payment','payment_allocation','receipt','receipt_allocation')
order by table_name, ordinal_position;

\echo ''
\echo '════════ 3. PRIMARY KEYS ═══════════════════════════════════════════════════'
select tc.table_name, tc.constraint_name,
       string_agg(kcu.column_name, ', ' order by kcu.ordinal_position) as pk_columns
from information_schema.table_constraints tc
join information_schema.key_column_usage kcu
  on kcu.constraint_name = tc.constraint_name and kcu.table_schema = tc.table_schema
where tc.table_schema = 'druthion_test' and tc.constraint_type = 'PRIMARY KEY'
  and tc.table_name in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                        'payment','payment_allocation','receipt','receipt_allocation')
group by tc.table_name, tc.constraint_name
order by tc.table_name;

\echo ''
\echo '════════ 4. FOREIGN KEYS — THE OWNERSHIP PATHS ═════════════════════════════'
-- ⚠️ THIS SECTION DECIDES THE RLS. A child table with exactly one FK to a
--    tenant-carrying parent inherits through it. A table with TWO such FKs is
--    the `tax_rate` shape — both paths must resolve to the SAME organization, and
--    picking one arbitrarily is a cross-tenant leak. The allocations are expected
--    to be exactly that shape, with money attached.
select src.relname       as child_table,
       con.conname       as constraint_name,
       (select string_agg(a.attname, ', ' order by k.ord)
          from unnest(con.conkey) with ordinality k(attnum, ord)
          join pg_attribute a on a.attrelid = con.conrelid and a.attnum = k.attnum)
                         as child_columns,
       tgt.relname       as parent_table,
       (select string_agg(a.attname, ', ' order by k.ord)
          from unnest(con.confkey) with ordinality k(attnum, ord)
          join pg_attribute a on a.attrelid = con.confrelid and a.attnum = k.attnum)
                         as parent_columns,
       con.confdeltype   as on_delete,
       con.confupdtype   as on_update
from pg_constraint con
join pg_class src on src.oid = con.conrelid
join pg_class tgt on tgt.oid = con.confrelid
join pg_namespace n on n.oid = src.relnamespace
where con.contype = 'f' and n.nspname = 'druthion_test'
  and src.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                      'payment','payment_allocation','receipt','receipt_allocation')
order by src.relname, con.conname;

\echo ''
\echo '════════ 5. WHICH OF THESE TABLES CARRY organization_id DIRECTLY? ══════════'
-- The one-line answer to "direct or inherited" per table.
select t.table_name,
       coalesce((select 'YES — ' || c.data_type
                   from information_schema.columns c
                  where c.table_schema = 'druthion_test'
                    and c.table_name = t.table_name
                    and c.column_name = 'organization_id'), 'no') as has_organization_id
from (values ('ar_invoice'),('ar_invoice_line'),('ap_invoice'),('ap_invoice_line'),
             ('payment'),('payment_allocation'),('receipt'),('receipt_allocation'))
     as t(table_name)
order by t.table_name;

\echo ''
\echo '════════ 6. CHECK / UNIQUE CONSTRAINTS ═════════════════════════════════════'
-- ⚠️ Read for what is ALREADY ENFORCED, so the migration does not duplicate it
--    and the product does not re-implement it in the browser. A CHECK on an
--    allocation amount, or a UNIQUE on an invoice number, is a business rule the
--    database already owns.
select rel.relname as table_name, con.conname as constraint_name,
       case con.contype when 'c' then 'CHECK' when 'u' then 'UNIQUE'
                        when 'x' then 'EXCLUDE' else con.contype::text end as kind,
       pg_get_constraintdef(con.oid) as definition
from pg_constraint con
join pg_class rel on rel.oid = con.conrelid
join pg_namespace n on n.oid = rel.relnamespace
where n.nspname = 'druthion_test' and con.contype in ('c','u','x')
  and rel.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                      'payment','payment_allocation','receipt','receipt_allocation')
order by rel.relname, con.contype, con.conname;

\echo ''
\echo '════════ 7. STATUS-LIKE COLUMNS AND THE VALUES ACTUALLY PRESENT ════════════'
-- ⚠️ THE VOCABULARY, NOT A GUESS AT IT. The ported product used DRAFT / APPROVED
--    / VOID / UNIDENTIFIED / IDENTIFIED / RETURNED / WRITTEN_OFF, but that was a
--    DIFFERENT schema (customer_invoice, vendor_payment…). Nothing says these
--    tables use the same words, and a value tested against the wrong casing does
--    not error — it silently never matches.
do $$
declare r record; v_sql text; v_out text;
begin
  for r in
    select c.table_name, c.column_name
    from information_schema.columns c
    where c.table_schema = 'druthion_test'
      and c.table_name in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                           'payment','payment_allocation','receipt','receipt_allocation')
      and (c.column_name = 'status' or c.column_name like '%status%'
           or c.column_name like '%_type%' or c.column_name like '%direction%'
           or c.column_name like '%method%')
    order by c.table_name, c.column_name
  loop
    v_sql := format(
      'select coalesce(string_agg(distinct coalesce(%I::text, ''<null>''), '' | ''), ''<table empty>'') from druthion_test.%I',
      r.column_name, r.table_name);
    execute v_sql into v_out;
    raise notice '% . %  ->  %', rpad(r.table_name, 20), rpad(r.column_name, 24), v_out;
  end loop;
end $$;

\echo ''
\echo '════════ 8. ⚠️ THE QUESTION THE DESIGN IS BLOCKED ON ═══════════════════════'
-- Six interface codes are registered over four header tables:
--   MFIN_MI_INVOICE  MFIN_MO_INVOICE
--   MFIN_MI_PAYMENT  MFIN_MO_PAYMENT
--   MFIN_MI_RECEIPT  MFIN_MO_RECEIPT
--
-- ar_invoice -> MI_INVOICE and ap_invoice -> MO_INVOICE are unambiguous.
-- `payment` and `receipt` are NOT: each may serve one direction or both.
--
-- ⚠️ WHY THIS DECIDES A SECURITY PROPERTY RATHER THAN A LABEL.
--    `fn_has_interface_privilege_in_org` takes an ARRAY of codes and ORs them.
--    If one table serves both directions and its policy passes
--    array['MFIN_MI_PAYMENT','MFIN_MO_PAYMENT'], then a user granted ONLY Money
--    In can read every Money Out payment in their organization. That is not a
--    tenant leak, but it is a real authorization failure, and the array
--    parameter makes it the easy thing to write.
--
-- Row counts, plus — where a party column exists — how the rows split across it.
-- ⚠️ A do-block rather than a UNION, so ONE missing table reports itself instead
--    of aborting the whole section. That is the same discipline the Stage 1
--    migration's preflight uses: refuse the part, report it, keep going.
do $$
declare
  t text;
  v_count bigint;
  v_split text;
begin
  foreach t in array array['ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                           'payment','payment_allocation','receipt','receipt_allocation']
  loop
    if to_regclass(format('druthion_test.%I', t)) is null then
      raise notice '% -> TABLE DOES NOT EXIST', rpad(t, 20);
      continue;
    end if;
    execute format('select count(*) from druthion_test.%I', t) into v_count;

    -- If the table names both a customer and a vendor, it may serve BOTH
    -- directions — which decides whether one interface code governs it or two.
    v_split := '';
    if exists (select 1 from information_schema.columns
                where table_schema = 'druthion_test' and table_name = t and column_name = 'customer_id')
       and exists (select 1 from information_schema.columns
                where table_schema = 'druthion_test' and table_name = t and column_name = 'vendor_id')
    then
      execute format(
        'select ''  [customer rows: '' || count(*) filter (where customer_id is not null)'
        ' || '', vendor rows: '' || count(*) filter (where vendor_id is not null) || '']'''
        ' from druthion_test.%I', t) into v_split;
    elsif exists (select 1 from information_schema.columns
                where table_schema = 'druthion_test' and table_name = t and column_name = 'customer_id')
    then
      v_split := '  [has customer_id only — looks single-direction, Money In]';
    elsif exists (select 1 from information_schema.columns
                where table_schema = 'druthion_test' and table_name = t and column_name = 'vendor_id')
    then
      v_split := '  [has vendor_id only — looks single-direction, Money Out]';
    end if;

    raise notice '% -> % rows%', rpad(t, 20), lpad(v_count::text, 7), v_split;
  end loop;
end $$;

\echo ''
\echo '════════ END. Paste sections 1-8 back. ═════════════════════════════════════'
