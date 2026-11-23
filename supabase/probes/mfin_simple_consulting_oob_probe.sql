-- ═════════════════════════════════════════════════════════════════════════════
-- MFIN SIMPLE CONSULTING — OOB / SEED-DATA CONTRACT PROBE. READ ONLY.
-- ═════════════════════════════════════════════════════════════════════════════
--
-- Paste into Supabase → SQL Editor → Run. It returns ONE table.
--
-- ⚠️ IT SELECTS ONLY. No DDL, no DML, no locks beyond a read. Safe on live, safe
--    to run twice. It creates nothing and inserts nothing — including none of the
--    code values it reports as missing.
--
-- Why it exists: the OOB brief names tables, columns, flags and a provisioning
-- function that DO NOT APPEAR ANYWHERE IN THIS REPOSITORY. A full-text search of
-- src/, supabase/, docs/ and e2e/ returns ZERO HITS for every one of:
--
--     service_item                 legal_entity_currency
--     fn_provision_mfin_simple_consulting                account_group
--     control_account              allow_manual_posting
--     customer_required            vendor_required        project_required
--     department_required          resource_required
--     tax_code_required            reconciliation_required
--
-- That is not evidence they are absent from the DATABASE — the frontend has
-- repeatedly turned out to know less than the live schema — but it does mean the
-- repository cannot answer the question. This probe asks the database directly,
-- and every section is written so that a MISSING object reports itself rather
-- than aborting the script.
--
-- ⚠️ HOW ABSENCE IS HANDLED. Sections 1-12 read the CATALOGS ONLY
--    (information_schema, pg_catalog), so a table that does not exist reports
--    '⚠️ NOT FOUND' instead of raising. Sections 13-15 read DATA, and therefore
--    name only two tables this repository demonstrably reads today —
--    `code_value` and `code_list` (src/features/mfin/services/
--    mfin-master-data.gateway.ts:1185-1207) — plus `country`. If one of those
--    three has been renamed, the script errors on THAT statement and the fix is
--    to delete section 13-15; sections 1-12 are unaffected.
--
-- ⚠️ SECTIONS 13-15 READ THROUGH THE SQL EDITOR, WHICH IS NOT SUBJECT TO RLS.
--    They describe every row in the table, not the rows the app's signed-in user
--    can see. That is deliberate for an inventory question, and it is a
--    different question from "can the frontend read this" — which sections 8-10
--    answer from the grants and policies instead.
--
-- Sections returned, in order:
--   01. TABLE PRESENT     does each named relation exist at all
--   02. ACCOUNT COL       the 14 columns the brief names, one row each
--   03. ACCOUNT ALL       every column on `account`, so nothing is missed
--   04. CODE_VALUE COL    the columns the brief names + the full list
--   05. CODE_LIST COL     the full list (the repo says `list_code` lives HERE)
--   06. LEGAL_ENTITY      functional currency + the real country relationship
--   07. PAYMENT_TERM      due-days and every other column
--   08. INVOICE COL       invoice_date / due_date / payment_term_id, AR and AP
--   09. CONSTRAINT        PK / FK / UNIQUE / CHECK on the OOB tables
--   10. RLS               row security enabled, and every policy
--   11. GRANT             what `authenticated` may do, per table
--   12. FUNCTION          provisioning + due-date automation + their triggers
--   13. CODE INVENTORY    ACTIVE code values per list the brief needs
--   14. PAYMENT_METHOD    split by country, as the brief asks
--   15. ACCOUNT GROUP     any live trace of MONEY_IN / MONEY_OUT / BS_CONTROL

-- ── The relations this probe asks about ─────────────────────────────────────
with targets(tbl) as (
  values
    ('account'), ('chart_of_accounts'), ('code_list'), ('code_value'),
    ('service_item'), ('legal_entity_currency'), ('legal_entity'),
    ('payment_term'), ('ar_invoice'), ('ap_invoice'),
    ('account_group'), ('customer'), ('vendor'), ('project'), ('country')
),

-- The account columns the OOB brief names, in its own order.
account_cols(col) as (
  values
    ('account_code'), ('account_name'), ('chart_of_accounts_id'),
    ('parent_account_id'), ('status'),
    ('control_account'), ('allow_manual_posting'), ('allow_posting'),
    ('customer_required'), ('vendor_required'), ('project_required'),
    ('department_required'), ('resource_required'),
    ('tax_code_required'), ('reconciliation_required')
),

-- The code_value columns the brief names. ⚠️ `list_code` and `code` are the
-- brief's spellings; this repository reads `code_list_id`, `value_code` and
-- `value_label` instead (mfin-master-data.gateway.ts:737). Both spellings are
-- probed so the answer names which one the database actually has.
code_value_cols(col) as (
  values
    ('country_id'), ('organization_id'), ('code_list_id'), ('list_code'),
    ('code'), ('value_code'), ('name'), ('value_label'), ('display_name'),
    ('label'), ('description'), ('status'), ('display_order')
),

-- The two tables whose security posture decides whether this phase is buildable
-- against an ordinary session at all.
oob_tables(tbl) as (values ('service_item'), ('legal_entity_currency')),

-- ⚠️ ONE list of the lists, used by BOTH the column report and the inventory,
--    so the two can never disagree about which lists were asked for.
wanted_lists(list_code) as (
  values
    ('CUSTOMER_TYPE'), ('CUSTOMER_CREDIT_STATUS'),
    ('VENDOR_TYPE'), ('VENDOR_STATUS'),
    ('PROJECT_TYPE'), ('PROJECT_STATUS'),
    ('BILLING_SCHEDULE'), ('PROJECT_PHASE'), ('BILLING_MODEL'),
    ('PAYMENT_METHOD'), ('CONTACT_ROLE')
),

-- ⚠️ MATERIALIZED, AND FILTERED TO PLAIN FUNCTIONS FIRST. `pg_get_functiondef`
--    RAISES on an aggregate — "array_agg is an aggregate function" — and the
--    planner is free to evaluate a WHERE clause before the schema join has
--    narrowed anything, so calling it inline killed the whole probe. Narrowing
--    to `prokind = 'f'` in a materialized CTE means the body search only ever
--    runs on rows that can answer it.
fns as materialized (
  select p.oid, p.proname, p.prosecdef, p.proowner, p.proacl, ns.nspname
  from pg_proc p
  join pg_namespace ns on ns.oid = p.pronamespace
  where ns.nspname in ('druthion_test', 'public')
    and p.prokind = 'f'
),

-- ⚠️ READ THROUGH `to_jsonb`, NEVER BY NAMING COLUMNS. The whole point of this
--    probe is that the column names are in doubt; a query that named them would
--    fail to parse on exactly the schema it was written to describe.
cv as (select to_jsonb(t) as j from druthion_test.code_value t),
cl as (select to_jsonb(t) as j from druthion_test.code_list  t),
ct as (select to_jsonb(t) as j from druthion_test.country    t),

-- Does `code_value` carry a country column at all? "No column" and "column
-- holding NULL" are different answers and the split below must not merge them.
cv_has_country as (
  select count(*) > 0 as present
  from information_schema.columns
  where table_schema = 'druthion_test' and table_name = 'code_value'
    and column_name = 'country_id'
),

-- Each code value joined to its list, by whichever key exists.
cv_joined as (
  select
    coalesce(cv.j->>'list_code', cl.j->>'list_code', cl.j->>'code', '(unresolved)') as list_code,
    coalesce(cv.j->>'status', '(no status column)')                                 as status,
    cv.j->>'country_id'                                                             as country_id,
    coalesce(cv.j->>'value_code', cv.j->>'code', '(no code column)')                as value_code,
    coalesce(cv.j->>'value_label', cv.j->>'name', cv.j->>'display_name',
             cv.j->>'label', '(no label column)')                                   as value_label
  from cv
  left join cl on cl.j->>'id' = cv.j->>'code_list_id'
)

-- ── 1. Does each relation exist at all ──────────────────────────────────────
select
  '01. TABLE PRESENT'                                             as section,
  t.tbl                                                          as subject,
  '(relation)'                                                   as item,
  case when to_regclass('druthion_test.' || t.tbl) is null
       then '⚠️ NOT FOUND' else 'present' end                    as fact,
  coalesce(c.relkind::text, '—')                                 as value,
  case c.relkind
    when 'r' then 'ordinary table'
    when 'v' then 'view'
    when 'm' then 'materialized view'
    when 'p' then 'partitioned table'
    when 'f' then 'foreign table'
    else 'nothing of this name in schema druthion_test'
  end                                                            as note
from targets t
left join pg_class c
  on c.oid = to_regclass('druthion_test.' || t.tbl)

union all

-- ── 2. The 15 account columns the brief names ───────────────────────────────
-- ⚠️ ONE ROW PER NAME, PRESENT OR NOT. A column that is simply absent from the
--    output reads as "not checked"; this says "⚠️ COLUMN NOT FOUND" out loud.
select
  '02. ACCOUNT COL', 'account', a.col,
  coalesce(c.data_type, '⚠️ COLUMN NOT FOUND'),
  coalesce(c.is_nullable, '—'),
  coalesce('default=' || c.column_default, 'no default')
    || case when c.is_identity = 'YES' then ' · IDENTITY' else '' end
    || case when c.is_generated <> 'NEVER' then ' · GENERATED' else '' end
from account_cols a
left join information_schema.columns c
  on  c.table_schema = 'druthion_test'
  and c.table_name   = 'account'
  and c.column_name  = a.col

union all

-- ── 3. Every column on `account` ────────────────────────────────────────────
-- Because the brief's list may be neither complete nor correctly spelled.
select
  '03. ACCOUNT ALL', 'account', c.column_name, c.data_type, c.is_nullable,
  coalesce('default=' || c.column_default, 'no default')
from information_schema.columns c
where c.table_schema = 'druthion_test' and c.table_name = 'account'

union all

-- ── 4. code_value: the named columns, then all of them ──────────────────────
select
  '04. CODE_VALUE COL', 'code_value', v.col,
  coalesce(c.data_type, '⚠️ COLUMN NOT FOUND'),
  coalesce(c.is_nullable, '—'),
  coalesce('default=' || c.column_default, 'no default')
from code_value_cols v
left join information_schema.columns c
  on  c.table_schema = 'druthion_test'
  and c.table_name   = 'code_value'
  and c.column_name  = v.col

union all

select
  '04. CODE_VALUE ALL', 'code_value', c.column_name, c.data_type, c.is_nullable,
  coalesce('default=' || c.column_default, 'no default')
from information_schema.columns c
where c.table_schema = 'druthion_test' and c.table_name = 'code_value'

union all

-- ── 5. code_list, in full ───────────────────────────────────────────────────
-- The repository believes `list_code` lives here rather than on `code_value`
-- (CODE_LIST_COLUMNS, mfin-master-data.gateway.ts:735). This settles it.
select
  '05. CODE_LIST ALL', 'code_list', c.column_name, c.data_type, c.is_nullable,
  coalesce('default=' || c.column_default, 'no default')
from information_schema.columns c
where c.table_schema = 'druthion_test' and c.table_name = 'code_list'

union all

-- ── 6. legal_entity: currency, and the REAL country relationship ────────────
select
  '06. LEGAL_ENTITY', 'legal_entity', c.column_name, c.data_type, c.is_nullable,
  coalesce('default=' || c.column_default, 'no default')
from information_schema.columns c
where c.table_schema = 'druthion_test' and c.table_name = 'legal_entity'
  and (c.column_name like '%currenc%' or c.column_name like '%countr%')

union all

-- Every FK out of legal_entity, so "which country relationship" is answered by
-- the constraint rather than by a column name that merely looks like one.
select
  '06. LEGAL_ENTITY FK', 'legal_entity', con.conname, 'FOREIGN KEY',
  pg_get_constraintdef(con.oid), '—'
from pg_constraint con
join pg_class     rel on rel.oid = con.conrelid
join pg_namespace ns  on ns.oid  = rel.relnamespace and ns.nspname = 'druthion_test'
where rel.relname = 'legal_entity' and con.contype = 'f'

union all

-- ── 7. payment_term, in full ────────────────────────────────────────────────
select
  '07. PAYMENT_TERM', 'payment_term', c.column_name, c.data_type, c.is_nullable,
  coalesce('default=' || c.column_default, 'no default')
from information_schema.columns c
where c.table_schema = 'druthion_test' and c.table_name = 'payment_term'

union all

-- ── 8. The three invoice date/term columns, on BOTH sides ───────────────────
select
  '08. INVOICE COL', t.tbl, t.col,
  coalesce(c.data_type, '⚠️ COLUMN NOT FOUND'),
  coalesce(c.is_nullable, '—'),
  coalesce('default=' || c.column_default, 'no default')
from (values
        ('ar_invoice', 'invoice_date'), ('ar_invoice', 'due_date'),
        ('ar_invoice', 'payment_term_id'),
        ('ap_invoice', 'invoice_date'), ('ap_invoice', 'due_date'),
        ('ap_invoice', 'payment_term_id')
     ) as t(tbl, col)
left join information_schema.columns c
  on  c.table_schema = 'druthion_test'
  and c.table_name   = t.tbl
  and c.column_name  = t.col

union all

-- ── 9. Structure of the two OOB tables, if they exist ───────────────────────
select
  '09. OOB COLUMN', c.table_name, c.column_name, c.data_type, c.is_nullable,
  coalesce('default=' || c.column_default, 'no default')
    || case when c.is_identity = 'YES' then ' · IDENTITY' else '' end
from information_schema.columns c
join oob_tables o on o.tbl = c.table_name
where c.table_schema = 'druthion_test'

union all

-- Every constraint on them: PK, FK, UNIQUE and CHECK in one pass, because a
-- CHECK refuses a write just as firmly as a NOT NULL.
select
  '09. OOB CONSTRAINT', rel.relname, con.conname,
  case con.contype
    when 'p' then 'PRIMARY KEY' when 'f' then 'FOREIGN KEY'
    when 'u' then 'UNIQUE'      when 'c' then 'CHECK'
    else con.contype::text end,
  coalesce(string_agg(att.attname, ', ' order by att.attnum), '—'),
  pg_get_constraintdef(con.oid)
from pg_constraint con
join pg_class     rel on rel.oid = con.conrelid
join pg_namespace ns  on ns.oid  = rel.relnamespace and ns.nspname = 'druthion_test'
join oob_tables   o   on o.tbl = rel.relname
left join lateral unnest(con.conkey) as k(attnum) on true
left join pg_attribute att on att.attrelid = rel.oid and att.attnum = k.attnum
group by rel.relname, con.conname, con.contype, con.oid

union all

-- ── 10. Row-level security, for every relation this probe cares about ───────
select
  '10. RLS', rel.relname, '(row security)',
  case when rel.relrowsecurity then 'ENABLED' else '⚠️ NOT ENABLED' end,
  case when rel.relforcerowsecurity then 'FORCED for the owner too' else 'not forced' end,
  (select count(*)::text from pg_policy p where p.polrelid = rel.oid) || ' policy/policies'
from pg_class rel
join pg_namespace ns on ns.oid = rel.relnamespace and ns.nspname = 'druthion_test'
join targets t on t.tbl = rel.relname
where rel.relkind = 'r'

union all

-- Each policy in full. `qual` is the USING clause, `with_check` the WITH CHECK.
select
  '10. POLICY', pol.tablename, pol.policyname,
  pol.cmd,
  array_to_string(pol.roles, ', '),
  'USING ' || coalesce(pol.qual, '(none)')
    || ' · WITH CHECK ' || coalesce(pol.with_check, '(none)')
from pg_policies pol
join targets t on t.tbl = pol.tablename
where pol.schemaname = 'druthion_test'

union all

-- ── 11. What `authenticated` may actually do ────────────────────────────────
-- ⚠️ THE VERDICT ROW. A table can be RLS-clean and still unusable because the
--    role holds no privilege, and the reverse. This reports the privilege; the
--    policies above decide which rows it reaches.
select
  '11. GRANT', t.tbl, g.grantee,
  string_agg(distinct g.privilege_type, ', ' order by g.privilege_type),
  '—',
  'privileges held on druthion_test.' || t.tbl
from targets t
join information_schema.role_table_grants g
  on  g.table_schema = 'druthion_test'
  and g.table_name   = t.tbl
where g.grantee in ('authenticated', 'anon', 'service_role', 'PUBLIC')
group by t.tbl, g.grantee

union all

-- And the explicit "no grant at all" answer, which the join above cannot give.
select
  '11. GRANT', o.tbl, 'authenticated',
  case when exists (
        select 1 from information_schema.role_table_grants g
        where g.table_schema = 'druthion_test' and g.table_name = o.tbl
          and g.grantee = 'authenticated')
       then '(see the row above)'
       else '⚠️ NO PRIVILEGE OF ANY KIND' end,
  '—',
  'a frontend session cannot use this table at all when this reads NO PRIVILEGE'
from oob_tables o

union all

-- ── 12. Functions: provisioning, and due-date automation ────────────────────
-- ⚠️ MATCHED BY NAME **AND** BY BODY. The brief names
--    `fn_provision_mfin_simple_consulting` and `fn_set_invoice_due_date`; if the
--    real objects are called something else, a name-only search reports "absent"
--    about behaviour that exists. The body search is what finds them anyway.
select
  '12. FUNCTION', f.nspname, f.proname || '(' || pg_get_function_arguments(f.oid) || ')',
  'returns ' || pg_get_function_result(f.oid),
  case f.prosecdef when true then 'SECURITY DEFINER' else 'SECURITY INVOKER' end,
  -- ⚠️ `proacl::text`, not `array_to_string(proacl::text[])`: `aclitem[]` has no
  --    cast to `text[]`, and that spelling fails to parse. A NULL acl is not
  --    "no access" — it is the default, which for a function is PUBLIC EXECUTE.
  'owner=' || pg_get_userbyid(f.proowner)
    || ' · acl=' || coalesce(f.proacl::text, '(default: PUBLIC EXECUTE)')
from fns f
where f.proname ilike '%provision%'
   or f.proname ilike '%simple_consulting%'
   or f.proname ilike '%due_date%'
   or f.proname ilike '%seed%'
   or f.proname ilike '%oob%'
   or pg_get_functiondef(f.oid) ilike '%simple_consulting%'
   or pg_get_functiondef(f.oid) ilike '%due_date%'

union all

-- Who may EXECUTE them, spelled out rather than left inside an aclitem[].
select
  '12. EXECUTE', f.nspname, f.proname,
  r.privilege_type, r.grantee,
  'routine_schema=' || r.specific_schema
from fns f
join information_schema.routine_privileges r
  on  r.specific_schema = f.nspname
  and r.routine_name    = f.proname
where (f.proname ilike '%provision%' or f.proname ilike '%simple_consulting%'
       or f.proname ilike '%due_date%')
  and r.grantee in ('authenticated', 'anon', 'service_role', 'PUBLIC')

union all

-- Every non-internal trigger on the tables that could carry due-date automation.
select
  '12. TRIGGER', rel.relname, tg.tgname,
  case when tg.tgenabled = 'D' then '⚠️ DISABLED' else 'enabled' end,
  '—',
  pg_get_triggerdef(tg.oid)
from pg_trigger tg
join pg_class     rel on rel.oid = tg.tgrelid
join pg_namespace ns  on ns.oid  = rel.relnamespace and ns.nspname = 'druthion_test'
join targets t on t.tbl = rel.relname
where not tg.tgisinternal

union all

-- ── 13. The code-value inventory the OOB phase depends on ───────────────────
-- ⚠️ ONE ROW PER LIST THE BRIEF NAMES, whether or not the list exists — the
--    same rule as section 2. "Zero active values" and "no such list" are
--    different problems with different fixes, and this keeps them apart.
select
  '13. CODE INVENTORY', 'code_value', w.list_code,
  case
    when not exists (select 1 from cv_joined j where j.list_code = w.list_code)
      then '⚠️ NO SUCH LIST (or no values under it)'
    else 'list present'
  end,
  (select count(*)::text from cv_joined j
    where j.list_code = w.list_code and upper(j.status) = 'ACTIVE') || ' ACTIVE',
  (select count(*)::text from cv_joined j where j.list_code = w.list_code) || ' row(s) total'
from wanted_lists w

union all

-- Every list code the database actually holds, because the brief's names are
-- assumptions and the real vocabulary may be spelled differently.
select
  '13. LISTS PRESENT', 'code_value', j.list_code,
  'distinct list_code',
  count(*) filter (where upper(j.status) = 'ACTIVE')::text || ' ACTIVE',
  count(*)::text || ' row(s) total'
from cv_joined j
group by j.list_code

union all

-- ── 14. PAYMENT_METHOD, split by country exactly as the brief asks ──────────
select
  '14. PAYMENT_METHOD', 'code_value',
  case
    when not (select present from cv_has_country) then '(no country_id column)'
    when j.country_id is null                     then 'country_id IS NULL'
    else 'country_id = ' || j.country_id
         || coalesce(' (' || (select coalesce(c.j->>'iso_code', c.j->>'country_code',
                                              c.j->>'iso2', c.j->>'code', c.j->>'country_name')
                              from ct c where c.j->>'id' = j.country_id) || ')', '')
  end,
  j.value_code,
  j.value_label,
  'status=' || j.status
from cv_joined j
where j.list_code = 'PAYMENT_METHOD'

union all

-- ── 15. Any live trace of the account grouping the brief assumes ────────────
-- ⚠️ SEARCHED AS DATA, NOT AS A COLUMN NAME. `MONEY_IN` and `MONEY_OUT` exist in
--    this system as MODULE codes (migration 20260912100000); the question here
--    is whether they also exist as an ACCOUNT classification, which is a
--    different thing entirely and must not be confused with the navigation rows.
select
  '15. ACCOUNT GROUP', 'code_value', j.list_code,
  'value matching the brief',
  j.value_code,
  j.value_label || ' · status=' || j.status
from cv_joined j
where upper(j.value_code) in ('MONEY_IN', 'MONEY_OUT', 'BS_CONTROL')
   or upper(j.list_code)  like '%ACCOUNT_GROUP%'

union all

-- Any relation whose NAME suggests account grouping, wherever it lives.
select
  '15. ACCOUNT GROUP', ns.nspname, rel.relname,
  'relation whose name contains "group"',
  rel.relkind::text,
  'checked because `account_group` appears nowhere in the repository'
from pg_class rel
join pg_namespace ns on ns.oid = rel.relnamespace
where ns.nspname in ('druthion_test', 'public')
  and rel.relkind in ('r', 'v', 'm', 'p')
  and rel.relname like '%group%'

order by 1, 2, 3, 5;
