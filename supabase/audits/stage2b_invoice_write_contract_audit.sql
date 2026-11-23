-- Stage 2B -- WRITE-CONTRACT AUDIT for Customer Invoice and Vendor Invoice.
--
-- v2: adds sections 13-18 (trigger BODIES, triggers on OTHER tables that write to
--     these four, function bodies, rules, the current table/column ACL, and views).
--     Section 14 is the important addition -- a trigger maintaining paid/outstanding
--     would live on the ALLOCATION tables, which section 6 cannot see.
--
-- ============================================================================
-- ⚠️ READ-ONLY. It creates nothing, changes nothing, and writes no row.
--    Safe to run against live. Run it, paste sections 1-18 back.
--
-- ⚠️ THIS IS THE psql EDITION. It uses \echo and returns many result sets, so
--    the SUPABASE SQL EDITOR shows only the LAST one. For the SQL Editor use
--    supabase/audits/stage2b/ -- eighteen standalone files, one result set each,
--    identical semantics. Start at stage2b/00_INDEX.md.
-- ============================================================================
--
-- WHY THIS EXISTS
-- ---------------
-- Stage 2A verified exactly TWO things about these four tables: that
-- `organization_id` is a bigint on the headers, and that ten key columns are
-- uuid. That is all it needed and all it checked.
--
-- The repository knows NOTHING ELSE about them. A full sweep of src/, supabase/
-- and docs/ turns up no column name for ar_invoice or ap_invoice beyond `id`,
-- `organization_id`, `ar_invoice_id` and `ap_invoice_id`.
--
-- ⚠️ THE PORTED VENDOR TREE DESCRIBES A DIFFERENT SCHEMA. Its tables are
--    `mfin.customer_invoice` and `mfin.vendor_invoice` -- different product,
--    different schema, different names. It is evidence of MEANING and of UX.
--    It is ZERO evidence about columns, types, defaults or constraints here.
--
-- So a write contract cannot be designed from the repository. Every question
-- below is one whose wrong answer produces a specific, named defect:
--
--   * a DEFAULT that already fills a column the form would also send
--     -> the form silently overrides a server decision
--   * a CHECK nobody knew about
--     -> inserts fail at runtime with a constraint name the UI cannot explain
--   * a UNIQUE on the invoice number
--     -> tells us whether the duplicate-number rule is enforced or merely hoped
--   * a TRIGGER that maintains totals
--     -> sending totals from the browser would fight it, and one side wins
--        silently
--   * a GENERATED column
--     -> writing it is an ERROR, not an override
--
-- Sections 10-12 cover the three questions that are not about these four tables
-- at all: whether document_sequence is wired to anything, what the accounting
-- period status vocabulary actually contains, and what currency/FX machinery
-- exists.

\pset pager off
\timing off

-- ============================================================================
-- 1. DO THE FOUR TABLES EXIST, AND HOW BIG ARE THEY?
-- ============================================================================
\echo '=== 1. TABLES ==='
select c.relname as table_name,
       c.relrowsecurity as rls_enabled,
       (select count(*) from pg_policy p where p.polrelid = c.oid) as policies,
       c.reltuples::bigint as approx_rows
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1;

-- ============================================================================
-- 2. ⚠️ EVERY COLUMN: TYPE, NULLABILITY, DEFAULT, GENERATED, IDENTITY.
--
-- This is the spine of the whole audit. `column_default` and `is_generated` are
-- the two that decide whether a column is the client's to send at all.
-- ============================================================================
\echo ''
\echo '=== 2. COLUMNS ==='
select c.relname                                       as table_name,
       a.attnum                                        as ord,
       a.attname                                       as column_name,
       format_type(a.atttypid, a.atttypmod)            as data_type,
       case when a.attnotnull then 'NOT NULL' else '' end as nullability,
       coalesce(pg_get_expr(d.adbin, d.adrelid), '')    as column_default,
       case a.attgenerated when 's' then 'GENERATED STORED' else '' end as generated,
       case a.attidentity when 'a' then 'IDENTITY ALWAYS'
                          when 'd' then 'IDENTITY BY DEFAULT' else '' end as identity
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
left join pg_attrdef d on d.adrelid = c.oid and d.adnum = a.attnum
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by c.relname, a.attnum;

-- ============================================================================
-- 3. ⚠️ CHECK CONSTRAINTS. Every one is a rule the write contract must respect
--    or the insert fails with a constraint name no screen can translate.
-- ============================================================================
\echo ''
\echo '=== 3. CHECK CONSTRAINTS ==='
select c.relname as table_name, con.conname as constraint_name,
       pg_get_constraintdef(con.oid) as definition
from pg_constraint con
join pg_class c on c.oid = con.conrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and con.contype = 'c'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1, 2;

-- ============================================================================
-- 4. ⚠️ UNIQUE CONSTRAINTS AND UNIQUE INDEXES.
--
--    Both, because a unique INDEX enforces uniqueness without being a
--    CONSTRAINT, and a partial unique index (`where status <> 'VOID'`) is
--    exactly how a "unique per non-void document" rule would be written.
--    Reading only pg_constraint would miss it.
--
--    THE QUESTION THIS ANSWERS: is the duplicate-invoice-number rule the
--    prototype enforces client-side actually enforced by the database?
-- ============================================================================
\echo ''
\echo '=== 4a. UNIQUE CONSTRAINTS ==='
select c.relname as table_name, con.conname as constraint_name,
       pg_get_constraintdef(con.oid) as definition
from pg_constraint con
join pg_class c on c.oid = con.conrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and con.contype in ('u','p')
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1, 2;

\echo ''
\echo '=== 4b. UNIQUE INDEXES (including partial) ==='
select c.relname as table_name, i.relname as index_name,
       pg_get_indexdef(x.indexrelid) as definition
from pg_index x
join pg_class c on c.oid = x.indrelid
join pg_class i on i.oid = x.indexrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and x.indisunique
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1, 2;

-- ============================================================================
-- 5. FOREIGN KEYS -- what each lookup column actually points at, and what the
--    delete/update rules are.
-- ============================================================================
\echo ''
\echo '=== 5. FOREIGN KEYS ==='
select c.relname as table_name, con.conname as constraint_name,
       pg_get_constraintdef(con.oid) as definition
from pg_constraint con
join pg_class c on c.oid = con.conrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and con.contype = 'f'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1, 2;

-- ============================================================================
-- 6. ⚠️ TRIGGERS. If a trigger maintains totals, or stamps a number, or writes
--    audit columns, then the client sending those values is FIGHTING it -- and
--    one of the two wins silently.
-- ============================================================================
\echo ''
\echo '=== 6. TRIGGERS ==='
select c.relname as table_name, t.tgname as trigger_name,
       pg_get_triggerdef(t.oid) as definition
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and not t.tgisinternal
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1, 2;

-- ============================================================================
-- 7. ⚠️ ANY FUNCTION THAT MENTIONS THESE TABLES.
--
--    A trusted create-invoice RPC may already exist. If it does, the frontend
--    contract is "call that function", not "insert these columns", and every
--    classification below it changes. Searched by body text across the whole
--    database, not just druthion_test.
-- ============================================================================
\echo ''
\echo '=== 7. FUNCTIONS REFERENCING THE INVOICE TABLES ==='
select n.nspname as schema, p.proname as function_name,
       pg_get_function_identity_arguments(p.oid) as args,
       case when p.prosecdef then 'DEFINER' else 'INVOKER' end as security,
       pg_get_function_result(p.oid) as returns
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname not in ('pg_catalog','information_schema')
  and p.prokind = 'f'
  and (p.prosrc ilike '%ar_invoice%' or p.prosrc ilike '%ap_invoice%')
order by 1, 2;

-- ============================================================================
-- 8. COLUMN COMMENTS -- the cheapest documentation there is, if anyone wrote any.
-- ============================================================================
\echo ''
\echo '=== 8. COLUMN COMMENTS ==='
select c.relname as table_name, a.attname as column_name,
       col_description(c.oid, a.attnum) as comment
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
  and col_description(c.oid, a.attnum) is not null
order by 1, a.attnum;

-- ============================================================================
-- 9. ⚠️ THE VALUES ACTUALLY PRESENT in the three status-shaped columns.
--
--    This lists the values that EXIST. It CANNOT list the values that are
--    ALLOWED -- only a CHECK constraint (section 3) or a product decision can
--    do that. Treat the output as a lower bound on the vocabulary and never as
--    the vocabulary itself.
--
--    Written defensively: these columns are named in the Stage 2B brief but the
--    repository has never seen them, so each is probed only if it exists.
-- ============================================================================
\echo ''
\echo '=== 9. DISTINCT VALUES IN STATUS-SHAPED COLUMNS ==='
do $$
declare
  r record;
  v_vals text;
  v_n bigint;
begin
  for r in
    select c.relname as tbl, a.attname as col
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
    where n.nspname = 'druthion_test'
      and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
      and a.attname in ('status','status_code','approval_status','match_status',
                        'line_purpose','exchange_rate_source','transaction_currency_code',
                        'functional_currency_code')
    order by c.relname, a.attname
  loop
    execute format(
      'select count(*), coalesce(string_agg(distinct coalesce(%I::text, ''<null>''), '', '' ), ''<no rows>'')
       from druthion_test.%I', r.col, r.tbl)
    into v_n, v_vals;
    raise notice '  %.% : % row(s) -> %', rpad(r.tbl, 16), rpad(r.col, 26), v_n, v_vals;
  end loop;
end $$;

-- ============================================================================
-- 10. ⚠️ IS document_sequence WIRED TO ANYTHING?
--
--     The repository administers this table (Stage 1c gave it a screen) and
--     NOTHING READS IT. No code anywhere assembles a number from prefix +
--     padding + next_number, and the admin screen deliberately renders no
--     specimen because the ORDER of those parts is established nowhere.
--
--     If no function below touches it, then invoice_number is not generated
--     today and "generate it" is a feature someone must design -- not a wiring
--     job.
-- ============================================================================
\echo ''
\echo '=== 10a. FUNCTIONS REFERENCING document_sequence ==='
select n.nspname as schema, p.proname as function_name,
       pg_get_function_identity_arguments(p.oid) as args,
       case when p.prosecdef then 'DEFINER' else 'INVOKER' end as security
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname not in ('pg_catalog','information_schema')
  and p.prokind = 'f' and p.prosrc ilike '%document_sequence%'
order by 1, 2;

\echo ''
\echo '=== 10b. document_type_code values present, and their parts ==='
select document_type_code, prefix, suffix, next_number, padding_length, reset_frequency, status
from druthion_test.document_sequence
order by document_type_code
limit 50;

\echo ''
\echo '=== 10c. NATIVE SEQUENCES that look invoice-shaped (a second numbering path) ==='
select c.relname as sequence_name
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and c.relkind = 'S'
  and (c.relname ilike '%invoice%' or c.relname ilike '%document%' or c.relname ilike '%number%')
order by 1;

-- ============================================================================
-- 11. ⚠️ THE ACCOUNTING PERIOD VOCABULARY.
--
--     "Must the period be OPEN before an invoice is created" cannot be answered
--     without knowing what OPEN is called -- and Stage 1c established that the
--     vocabulary is NOT established: statusCode/openedAt/closedAt are on the
--     live table, are displayed read-only, and were deliberately excluded from
--     every write contract for exactly this reason.
--
--     This lists what is present. It does not make it a vocabulary.
-- ============================================================================
\echo ''
\echo '=== 11a. accounting_period status_code values present ==='
select status_code, count(*) as periods,
       count(*) filter (where opened_at is not null) as with_opened_at,
       count(*) filter (where closed_at is not null) as with_closed_at
from druthion_test.accounting_period
group by status_code order by 1;

\echo ''
\echo '=== 11b. fiscal_year status_code values present ==='
select status_code, count(*) as years,
       count(*) filter (where opened_at is not null) as with_opened_at,
       count(*) filter (where closed_at is not null) as with_closed_at
from druthion_test.fiscal_year
group by status_code order by 1;

\echo ''
\echo '=== 11c. any CHECK on those status columns (the only real vocabulary) ==='
select c.relname as table_name, con.conname, pg_get_constraintdef(con.oid) as definition
from pg_constraint con
join pg_class c on c.oid = con.conrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and con.contype = 'c'
  and c.relname in ('accounting_period','fiscal_year')
order by 1, 2;

-- ============================================================================
-- 12. ⚠️ CURRENCY AND FX.
--
--     `accounting_book.functional_currency_code` is already verified live
--     schema (Stage 1c reads it), which is real evidence that functional
--     currency is a property of the BOOK rather than something a user types on
--     an invoice.
--
--     What is NOT established is where an exchange RATE comes from. If 12b
--     returns nothing, there is no rate table, and `exchange_rate` on an
--     invoice has no source other than the user -- which is a product decision,
--     not a wiring decision.
-- ============================================================================
\echo ''
\echo '=== 12a. accounting_book functional currencies in use ==='
select functional_currency_code, count(*) as books
from druthion_test.accounting_book
group by functional_currency_code order by 1;

\echo ''
\echo '=== 12b. ANY table that looks like an FX rate source ==='
select c.relname as table_name,
       (select string_agg(a.attname, ', ' order by a.attnum)
        from pg_attribute a where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped) as columns
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and c.relkind in ('r','p','v','m')
  and (c.relname ilike '%exchange%' or c.relname ilike '%fx%'
       or (c.relname ilike '%rate%' and c.relname not ilike '%tax%'))
order by 1;

\echo ''
\echo '=== 12c. currency table shape (is it a closed list?) ==='
select a.attname as column_name, format_type(a.atttypid, a.atttypmod) as data_type
from pg_class c join pg_namespace n on n.oid = c.relnamespace
join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
where n.nspname = 'druthion_test' and c.relname = 'currency'
order by a.attnum;

-- ============================================================================
-- 13. ⚠️ TRIGGER FUNCTION BODIES.
--
--     Section 6 returns `pg_get_triggerdef`, which names the function but does
--     NOT show what it does. A trigger called `trg_ar_invoice_biu` tells you
--     nothing about whether it stamps a number, recomputes totals or writes an
--     audit column -- and every one of those changes the write contract.
-- ============================================================================
\echo ''
\echo '=== 13. BODIES OF TRIGGER FUNCTIONS ON THE FOUR TABLES ==='
select distinct fn.proname as function_name, pg_get_functiondef(fn.oid) as definition
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
join pg_proc fn on fn.oid = t.tgfoid
where n.nspname = 'druthion_test' and not t.tgisinternal
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1;

-- ============================================================================
-- 14. ⚠️ TRIGGERS ON *OTHER* TABLES THAT WRITE TO THE INVOICE TABLES.
--
--     THIS IS THE ONE SECTION 6 CANNOT SEE, AND IT IS THE ONE MOST LIKELY TO
--     MATTER. If `paid_txn_amount` / `outstanding_txn_amount` are maintained
--     automatically, the trigger that does it almost certainly lives on
--     `receipt_allocation` or `payment_allocation` -- NOT on the invoice --
--     because that is where the event happens.
--
--     A trigger found here settles question 1.4 outright: it means paid and
--     outstanding are STORED AND MAINTAINED, and nothing else may ever write
--     them.
-- ============================================================================
\echo ''
\echo '=== 14. TRIGGERS ELSEWHERE WHOSE FUNCTION TOUCHES THE INVOICE TABLES ==='
select c.relname as trigger_on_table, t.tgname as trigger_name,
       fn.proname as function_name,
       pg_get_triggerdef(t.oid) as trigger_definition
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
join pg_proc fn on fn.oid = t.tgfoid
where n.nspname = 'druthion_test' and not t.tgisinternal
  and c.relname not in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
  and (fn.prosrc ilike '%ar_invoice%' or fn.prosrc ilike '%ap_invoice%')
order by 1, 2;

\echo ''
\echo '=== 14b. …and their bodies ==='
select distinct fn.proname as function_name, pg_get_functiondef(fn.oid) as definition
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
join pg_proc fn on fn.oid = t.tgfoid
where n.nspname = 'druthion_test' and not t.tgisinternal
  and c.relname not in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
  and (fn.prosrc ilike '%ar_invoice%' or fn.prosrc ilike '%ap_invoice%')
order by 1;

-- ============================================================================
-- 15. ⚠️ BODIES of the functions section 7 found.
--
--     If a trusted create-invoice RPC already exists, its body IS the write
--     contract and everything designed around "insert these columns" is moot.
--     Section 7 says whether one exists; this says what it does.
-- ============================================================================
\echo ''
\echo '=== 15. BODIES OF FUNCTIONS REFERENCING THE INVOICE TABLES ==='
select n.nspname as schema, p.proname as function_name, pg_get_functiondef(p.oid) as definition
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname not in ('pg_catalog','information_schema')
  and p.prokind = 'f'
  and (p.prosrc ilike '%ar_invoice%' or p.prosrc ilike '%ap_invoice%')
order by 1, 2;

-- ============================================================================
-- 16. ⚠️ RULES. Rare, and catastrophic to miss: a RULE silently REWRITES a
--     write into something else. An INSERT that appears to succeed may have
--     gone somewhere other than where it was aimed.
-- ============================================================================
\echo ''
\echo '=== 16. RULES ON THE FOUR TABLES ==='
select c.relname as table_name, r.rulename, pg_get_ruledef(r.oid) as definition
from pg_rewrite r
join pg_class c on c.oid = r.ev_class
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
  and r.rulename <> '_RETURN'
order by 1, 2;

-- ============================================================================
-- 17. ⚠️ THE CURRENT ACL, TABLE AND COLUMN LEVEL.
--
--     Needed as the BASELINE before anything is revoked. Two reasons:
--
--       * If column-level privileges already exist, a table-level revoke would
--         not be the whole picture and a table-level grant would not restore it.
--       * Any design that routes writes through an RPC has to know exactly what
--         it is taking away -- and a restore point can only record what it
--         measured first. This is the same discipline 20260913190000 uses.
-- ============================================================================
\echo ''
\echo '=== 17a. TABLE-LEVEL privileges ==='
select c.relname as table_name, coalesce(g.rolname, 'PUBLIC') as grantee,
       string_agg(a.privilege_type, ', ' order by a.privilege_type) as privileges
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
cross join lateral aclexplode(c.relacl) a
left join pg_roles g on g.oid = a.grantee
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
group by 1, 2 order by 1, 2;

\echo ''
\echo '=== 17b. COLUMN-LEVEL privileges (usually none -- non-empty is significant) ==='
select c.relname as table_name, att.attname as column_name,
       coalesce(g.rolname, 'PUBLIC') as grantee, a.privilege_type
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
join pg_attribute att on att.attrelid = c.oid and att.attnum > 0 and not att.attisdropped
cross join lateral aclexplode(att.attacl) a
left join pg_roles g on g.oid = a.grantee
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1, 2, 3;

-- ============================================================================
-- 18. ⚠️ VIEWS over the invoice tables.
--
--     An auto-updatable view is a WRITE PATH. Revoking INSERT on the table and
--     leaving a writable view over it closes the front door and leaves a window
--     open, so any view found here has to be part of whatever gets locked down.
-- ============================================================================
\echo ''
\echo '=== 18. VIEWS / MATERIALIZED VIEWS REFERENCING THE INVOICE TABLES ==='
select n.nspname as schema, c.relname as view_name,
       case c.relkind when 'v' then 'view' when 'm' then 'matview' end as kind,
       case when c.relkind = 'v' then
         (select count(*) from information_schema.views v
          where v.table_schema = n.nspname and v.table_name = c.relname
            and v.is_insertable_into = 'YES')::text
       else 'n/a' end as insertable
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where c.relkind in ('v','m')
  and n.nspname not in ('pg_catalog','information_schema')
  and (pg_get_viewdef(c.oid) ilike '%ar_invoice%' or pg_get_viewdef(c.oid) ilike '%ap_invoice%')
order by 1, 2;

\echo ''
\echo '=== AUDIT COMPLETE -- paste sections 1-18 back. Nothing was changed. ==='
