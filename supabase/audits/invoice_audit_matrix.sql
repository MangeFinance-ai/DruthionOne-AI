-- ============================================================================
-- READ-ONLY. Audit matrix for the server-created financial rows.
--
-- Run against the LIVE database. It writes nothing: every statement is a
-- SELECT, there is no transaction to commit, and it can be run at any time.
--
--     psql "<connection string>" -f supabase/audits/invoice_audit_matrix.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- The live AR invoice submission failed with
--
--     null value in column "created_by" of relation "ar_invoice_line"
--
-- ⚠️ A 23502 NAMES ONLY THE FIRST OFFENDING COLUMN IN DECLARATION ORDER. That
--    message says nothing about `updated_by`, `created_at` or `updated_at`, and
--    nothing about the AP twin. Fixing one column at a time is how
--    `legal_entity` took five round trips and `project` would have taken six.
--    Section 1 replaces that loop with one read.
--
-- ⚠️ AND THE HARNESS COULD NOT ANSWER IT. `invoice_write_contract_fixture.sql`
--    declared both line tables with NO audit columns at all, so sixty-three
--    behaviour checks ran green over a table shape that does not exist. Section
--    1 is the reading that fixture should always have been built from.
-- ============================================================================

\pset pager off
\echo ''
\echo '=== 1. THE AUDIT MATRIX =================================================='
\echo '   nullable? default? server-generated? -- for every audit column on every'
\echo '   server-created financial table, header and child alike.'
\echo ''

select
  c.table_name,
  c.column_name,
  c.data_type,
  c.is_nullable                                    as nullable,
  coalesce(c.column_default, '(none)')             as "default",
  -- ⚠️ "Server generated" means the DATABASE fills it without being told:
  --    a default, an identity, or a generated column. A value the RPC writes
  --    explicitly is NOT server-generated -- it is application-supplied, which
  --    is exactly the distinction this whole defect turned on.
  case
    when c.is_identity = 'YES'            then 'identity'
    when c.is_generated <> 'NEVER'        then 'generated'
    when c.column_default is not null     then 'default'
    else 'NO -- the writer must supply it'
  end                                              as server_generated
from information_schema.columns c
where c.table_schema = 'druthion_test'
  and c.table_name in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                       'receipt','receipt_allocation','payment','payment_allocation')
  and c.column_name in ('created_at','created_by','updated_at','updated_by')
order by
  case c.table_name
    when 'ar_invoice' then 1 when 'ar_invoice_line' then 2
    when 'ap_invoice' then 3 when 'ap_invoice_line' then 4
    when 'receipt' then 5 when 'receipt_allocation' then 6
    when 'payment' then 7 else 8 end,
  case c.column_name
    when 'created_by' then 1 when 'updated_by' then 2
    when 'created_at' then 3 else 4 end;

\echo ''
\echo '=== 2. WHICH OF THEM THE RPCs ACTUALLY WRITE ============================='
\echo '   Read from the INSTALLED function bodies, not from the repository, so it'
\echo '   reports what this database will really do.'
\echo ''

-- ⚠️ MATCHED WITHIN THE INSERT STATEMENT, NOT ANYWHERE IN THE BODY. Every one
--    of these functions stamps its HEADER, so a body-wide search for
--    "created_by" reports every function as correct -- including the two that
--    are broken. `[^;]*` keeps the match inside one statement.
with target as (
  select * from (values
    ('fn_mfin_create_ar_invoice', 'ar_invoice',          'header'),
    ('fn_mfin_create_ar_invoice', 'ar_invoice_line',     'child'),
    ('fn_mfin_create_ap_invoice', 'ap_invoice',          'header'),
    ('fn_mfin_create_ap_invoice', 'ap_invoice_line',     'child'),
    ('fn_mfin_create_receipt',    'receipt',             'header'),
    ('fn_mfin_create_payment',    'payment',             'header'),
    ('fn_mfin_allocate_receipt',  'receipt_allocation',  'child'),
    ('fn_mfin_allocate_payment',  'payment_allocation',  'child')
  ) as t(fn, tbl, kind)
)
select
  t.fn,
  t.tbl,
  t.kind,
  case when p.prosrc is null then '(function missing)'
       when p.prosrc ~ ('insert into druthion_test\.' || t.tbl || '\s*\([^;]*created_by') then 'yes'
       else '⚠️ NO' end                                  as stamps_created_by,
  case when p.prosrc is null then '(function missing)'
       when p.prosrc ~ ('insert into druthion_test\.' || t.tbl || '\s*\([^;]*updated_by') then 'yes'
       else '⚠️ NO' end                                  as stamps_updated_by,
  case when p.prosrc is null then '(function missing)'
       when p.prosrc ~ ('insert into druthion_test\.' || t.tbl || '\s*\([^;]*created_at') then 'yes'
       else '⚠️ NO' end                                  as stamps_created_at,
  case when p.prosrc is null then '(function missing)'
       when p.prosrc ~ ('insert into druthion_test\.' || t.tbl || '\s*\([^;]*updated_at') then 'yes'
       else '⚠️ NO' end                                  as stamps_updated_at
from target t
left join pg_proc p on p.proname = t.fn
  and p.pronamespace = (select oid from pg_namespace where nspname = 'druthion_test')
order by t.fn, t.kind desc;

\echo ''
\echo '=== 3. THE ACTOR SOURCE EACH FUNCTION USES =============================='
\echo '   auth.uid() is the authenticated caller and is correct. app_user.user_id'
\echo '   is a bigint and is NOT an audit identity. A literal uuid is a hard-coded'
\echo '   actor. A payload key means the CLIENT names the author of a financial row.'
\echo ''

select
  p.proname,
  case when p.prosrc ~ 'auth\.uid\(\)' then 'yes' else '⚠️ NO' end       as uses_auth_uid,
  case when p.prosrc ~* 'app_user\s*\.\s*user_id' then '⚠️ YES'
       else 'no' end                                                     as uses_app_user_user_id,
  case when p.prosrc ~* '''[0-9a-f]{8}-[0-9a-f]{4}-' then '⚠️ YES'
       else 'no' end                                                     as has_literal_uuid,
  case when p.prosrc ~* '(p_header|p_payload|v_line)\s*->>\s*''created(_|)by''' then '⚠️ YES'
       else 'no' end                                                     as reads_actor_from_payload,
  case when p.prosrc ~ 'auth\.uid\(\) is null|v_actor is null' then 'yes'
       else '⚠️ NO' end                                                  as refuses_when_unauthenticated
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'druthion_test'
  and p.proname in ('fn_mfin_create_ar_invoice','fn_mfin_create_ap_invoice',
                    'fn_mfin_create_receipt','fn_mfin_create_payment',
                    'fn_mfin_allocate_receipt','fn_mfin_allocate_payment',
                    'fn_mfin_update_ar_invoice','fn_mfin_update_ap_invoice')
order by p.proname;

\echo ''
\echo '=== 4. WHAT THE FAILED ATTEMPT LEFT BEHIND =============================='
\echo '   Expected after a failed create: 0 / 0 / 0 / 0, and next_number unchanged.'
\echo ''

select
  (select count(*) from druthion_test.ar_invoice)       as ar_invoices,
  (select count(*) from druthion_test.ar_invoice_line)  as ar_invoice_lines,
  (select count(*) from druthion_test.ap_invoice)       as ap_invoices,
  (select count(*) from druthion_test.ap_invoice_line)  as ap_invoice_lines;

-- ⚠️ ORPHANS COUNTED SEPARATELY FROM TOTALS. "0 invoices" and "no orphans" are
--    different claims, and once real invoices exist only the second one still
--    means anything.
select
  (select count(*) from druthion_test.ar_invoice i
    where not exists (select 1 from druthion_test.ar_invoice_line l where l.ar_invoice_id = i.id))
                                                        as ar_headers_with_no_lines,
  (select count(*) from druthion_test.ap_invoice i
    where not exists (select 1 from druthion_test.ap_invoice_line l where l.ap_invoice_id = i.id))
                                                        as ap_headers_with_no_lines;

\echo ''
\echo '   The numbering sequences. A rolled-back caller must not have consumed one:'
\echo '   fn_mfin_issue_document_number is a plain UPDATE ... RETURNING in the'
\echo '   caller''s own transaction -- no sequence object, no autonomous'
\echo '   transaction -- so an aborted create gives the number back.'
\echo ''

select organization_id, legal_entity_id, document_type_code, fiscal_year_id,
       prefix, suffix, next_number, padding_length, reset_frequency, status
from druthion_test.document_sequence
order by organization_id, document_type_code;

\echo ''
\echo '=== 5. UNSTAMPED ROWS ALREADY IN THE TABLES ============================='
\echo '   Should be 0 everywhere. A non-zero count means rows were written by'
\echo '   something other than these RPCs.'
\echo ''

-- ⚠️ EVERY TABLE IS RESOLVED THROUGH to_regclass FIRST. A plain UNION over
--    eight table names aborts the whole script on the first table a given
--    database does not have -- and the operator then sees an error instead of
--    the five sections that ran fine. Missing tables are reported as missing.
select
  t.tbl,
  case when to_regclass('druthion_test.' || t.tbl) is null then null
       else (xpath('/row/c/text()',
              query_to_xml(format('select count(*) filter (where created_by is null) as c
                                     from druthion_test.%I', t.tbl), false, true, '')))[1]::text::bigint
  end as null_created_by,
  case when to_regclass('druthion_test.' || t.tbl) is null then null
       else (xpath('/row/c/text()',
              query_to_xml(format('select count(*) filter (where updated_by is null) as c
                                     from druthion_test.%I', t.tbl), false, true, '')))[1]::text::bigint
  end as null_updated_by,
  case when to_regclass('druthion_test.' || t.tbl) is null then 'TABLE NOT PRESENT' else 'ok' end as present
from (values ('ar_invoice'),('ar_invoice_line'),('ap_invoice'),('ap_invoice_line'),
             ('receipt'),('receipt_allocation'),('payment'),('payment_allocation')) as t(tbl);

\echo ''
\echo '=== 6. ANYTHING ELSE THAT COULD BE FILLING THESE COLUMNS ================'
\echo '   Triggers on the eight tables. If a BEFORE INSERT trigger stamps audit'
\echo '   columns, the RPC fix is redundant -- and if one stamps them with the'
\echo '   DEFINER rather than the caller, it is actively wrong.'
\echo ''

select c.relname as table_name, t.tgname as trigger_name,
       pg_get_triggerdef(t.oid) as definition
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test'
  and not t.tgisinternal
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                    'receipt','receipt_allocation','payment','payment_allocation')
order by c.relname, t.tgname;

\echo ''
\echo '   (no rows above means no trigger fills them -- the writer must)'
\echo ''
