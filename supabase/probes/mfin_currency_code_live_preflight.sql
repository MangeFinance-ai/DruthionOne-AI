-- ═══════════════════════════════════════════════════════════════════════════════
-- MFIN CURRENCY CODE FOUNDATION -- LIVE PREFLIGHT (READ-ONLY)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- Run BEFORE 20260930195000_mfin_currency_code_foundation.sql, as the role that will apply
-- it. Reports the exact live baseline of mfin.currency.currency_code and its 17
-- referencing columns, the data in all 18 columns, what the ALTER would touch, and what a
-- later currency seed needs. Every row is PASS / FAIL / INFO. Any FAIL = do not apply.
--
-- ⚠️ READ-ONLY: BEGIN / SET LOCAL transaction_read_only / ROLLBACK. No DDL, no DML, no
--    nextval(). Table data is read through query_to_xml behind existence guards.
-- ⚠️ LIFECYCLE-AWARE: the 18 columns must be ALL character(1) (not applied) or ALL
--    character(3) (applied). A mix FAILs.
-- ⚠️ Section B answers "how do the FK-backed tables satisfy their FKs while mfin.currency
--    is empty?": per column it shows rows, non-NULL values, distinct values and orphans.
--    With an empty parent the only legitimate answer is "every value is NULL".
--
--   \i supabase/probes/mfin_currency_code_live_preflight.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;
set local transaction_read_only = on;

with
target(ord, tbl, col) as (values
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
  (17, 'vendor', 'default_currency_code')
),
cur as (select to_regclass('mfin.currency') as oid),
col as (
  select t.ord, t.tbl, t.col, c.oid as relid, c.relkind, c.relispartition, a.attnum, a.attnotnull, a.atttypid, a.atttypmod,
         format_type(a.atttypid, a.atttypmod) as typ, a.attgenerated, a.attidentity,
         (select pg_get_expr(d.adbin, d.adrelid) from pg_attrdef d where d.adrelid = c.oid and d.adnum = a.attnum) as dflt,
         (select co.collname from pg_collation co where co.oid = a.attcollation) as coll
  from target t
  left join pg_class c on c.oid = to_regclass('mfin.' || quote_ident(t.tbl))
  left join pg_attribute a on a.attrelid = c.oid and a.attname = t.col and not a.attisdropped
),
fk as (
  select con.oid, con.conname, con.conrelid, con.conrelid::regclass::text as rel, con.conkey, con.confkey, con.confdeltype, con.confupdtype,
         con.confmatchtype, con.condeferrable, con.condeferred, con.convalidated, pg_get_constraintdef(con.oid) as def
  from pg_constraint con, cur where con.contype = 'f' and con.confrelid = cur.oid
),
fk_col as (
  select c.ord, c.tbl, c.col,
         (select count(*) from fk where fk.conrelid = c.relid and fk.conkey = array[c.attnum]::int2[]
            and fk.confkey = array[(select attnum from pg_attribute, cur where attrelid = cur.oid and attname = 'currency_code')]::int2[]) as n_fk,
         (select string_agg(fk.conname || ' [del=' || fk.confdeltype::text || ' upd=' || fk.confupdtype::text || ' match=' || fk.confmatchtype::text
                            || ' deferrable=' || fk.condeferrable || ' deferred=' || fk.condeferred || ' validated=' || fk.convalidated || ']', '; ')
            from fk where fk.conrelid = c.relid and c.attnum = any (fk.conkey)) as fk_desc
  from col c where c.ord > 0
),
state as (
  select count(*) filter (where atttypid = 'bpchar'::regtype and atttypmod = 5) as n1,
         count(*) filter (where atttypid = 'bpchar'::regtype and atttypmod = 7) as n3,
         count(*) as n
  from col
),
st as (select case when n1 = 18 then 'baseline' when n3 = 18 then 'applied' else 'MIXED' end as s from state),
deps as (
  select distinct pg_describe_object(d.classid, d.objid, d.objsubid) || ' -> ' || c.tbl || '.' || c.col as dep
  from col c join pg_depend d on d.refclassid = 'pg_class'::regclass and d.refobjid = c.relid and d.refobjsubid = c.attnum
  where d.deptype in ('n', 'a')
    and d.classid <> 'pg_constraint'::regclass
    and not (d.classid = 'pg_class'::regclass and exists (select 1 from pg_class ic where ic.oid = d.objid and ic.relkind in ('i', 'I')))
    and not (d.classid = 'pg_attrdef'::regclass and exists (select 1 from pg_attrdef ad where ad.oid = d.objid and ad.adrelid = c.relid and ad.adnum = c.attnum))
),
-- Data, per column (only when the column exists).
dq as (
  select c.ord, c.tbl, c.col,
         case when c.attnum is null then null else
           (xpath('/row/v/text()', query_to_xml(format(
             'select (select count(*) from mfin.%1$I) || ''|'' || count(%2$I) || ''|'' || count(distinct %2$I) || ''|'' || '
             || 'coalesce(string_agg(distinct ''['' || %2$I::text || '']'', '','') filter (where %2$I is not null), '''') || ''|'' || '
             || case when c.ord = 0 then '''0''' else
                  format('(select count(*) from mfin.%1$I x where x.%2$I is not null and not exists (select 1 from mfin.currency p where p.currency_code = x.%2$I))', c.tbl, c.col) end
             || ' || ''|'' || count(*) filter (where %2$I is not null and %2$I::text !~ ''^[A-Z]{3}$'') as v from mfin.%1$I', c.tbl, c.col),
             false, true, '')))[1]::text end as v
  from col c
),
data as (
  select ord, tbl, col, v,
         split_part(v, '|', 1)::bigint as rows_n, split_part(v, '|', 2)::bigint as nonnull, split_part(v, '|', 3)::bigint as distinct_n,
         split_part(v, '|', 4) as vals, split_part(v, '|', 5)::bigint as orphans, split_part(v, '|', 6)::bigint as non_iso
  from dq where v is not null
),
ccols as (
  select a.attname::text as col, format_type(a.atttypid, a.atttypmod) as typ, a.attnotnull,
         (select pg_get_expr(d.adbin, d.adrelid) from pg_attrdef d where d.adrelid = a.attrelid and d.adnum = a.attnum) as dflt
  from pg_attribute a, cur where a.attrelid = cur.oid and a.attnum > 0 and not a.attisdropped
),
checks(seq, section, check_name, verdict, detail) as (

-- ═════ A. Catalog baseline ═════
select 1, 'A', 'session_replication_role is origin (foreign keys are enforced in this session)',
       case when current_setting('session_replication_role') = 'origin' then 'PASS' else 'FAIL' end, current_setting('session_replication_role')
union all
select 2, 'A', 'the 13 tables exist and are plain tables (no partitioning / inheritance)',
       case when not exists (select 1 from col where relid is null or relkind <> 'r' or relispartition)
             and not exists (select 1 from col c join pg_inherits i on i.inhrelid = c.relid or i.inhparent = c.relid) then 'PASS' else 'FAIL' end,
       coalesce((select string_agg(distinct tbl || coalesce('(' || relkind::text || ')', '(MISSING)'), ', ') from col where relid is null or relkind <> 'r' or relispartition), 'all 13 present')
union all
select 3, 'A', 'the 18 columns are ALL character(1) (baseline) or ALL character(3) (applied); never mixed; none generated / identity',
       case when (select s from st) <> 'MIXED' and not exists (select 1 from col where attgenerated <> '' or attidentity <> '') then 'PASS' else 'FAIL' end,
       'state=' || (select s from st) || ' | ' || (select string_agg(tbl || '.' || col || '=' || coalesce(typ, 'MISSING'), ', ' order by ord) from col)
union all
select 4, 'A', 'mfin.currency has exactly one key: PRIMARY KEY (currency_code)',
       case when (select count(*) from pg_constraint, cur where conrelid = cur.oid and contype in ('p', 'u')) = 1
             and exists (select 1 from pg_constraint, cur where conrelid = cur.oid and contype = 'p' and pg_get_constraintdef(pg_constraint.oid) = 'PRIMARY KEY (currency_code)')
            then 'PASS' else 'FAIL' end,
       coalesce((select string_agg(conname || ': ' || pg_get_constraintdef(pg_constraint.oid), '; ') from pg_constraint, cur where conrelid = cur.oid and contype in ('p','u')), 'none')
union all
select 5, 'A', 'EXACTLY the 17 foreign keys reference mfin.currency (18 once WFO-10 is applied), one single-column FK per listed column onto currency_code',
       case when (select count(*) from fk_col where n_fk = 1) = 17
             and (select count(*) from fk) = 17 + case when exists (select 1 from fk where rel = 'wfo.wfo_employee_compensation') then 1 else 0 end
            then 'PASS' else 'FAIL' end,
       (select count(*) from fk) || ' FK(s): ' || coalesce((select string_agg(rel || '.' || conname, ', ' order by rel, conname) from fk), 'none')
       || coalesce(' | columns WITHOUT exactly one FK: ' || (select string_agg(tbl || '.' || col || '=' || n_fk, ', ') from fk_col where n_fk <> 1), '')
union all
select 6, 'A', 'no currency column takes part in any OTHER foreign key, and nothing references the child currency columns',
       case when not exists (select 1 from pg_constraint con join col c on con.conrelid = c.relid and c.attnum = any (con.conkey), cur
                             where con.contype = 'f' and con.confrelid <> cur.oid)
             and not exists (select 1 from pg_constraint con join col c on con.confrelid = c.relid and c.attnum = any (con.confkey) where con.contype = 'f' and c.ord > 0)
            then 'PASS' else 'FAIL' end, ''
union all
select 7, 'A', 'nothing but own constraints, indexes and defaults depends on the 18 columns (no view, rule, policy, trigger definition or SQL-body function)',
       case when not exists (select 1 from deps) then 'PASS' else 'FAIL' end, coalesce((select string_agg(dep, '; ') from deps), 'none')
union all
select 8, 'A', 'every RI trigger of the currency FKs is enabled',
       case when not exists (select 1 from fk join pg_trigger tg on tg.tgconstraint = fk.oid where tg.tgenabled <> 'O') then 'PASS' else 'FAIL' end,
       coalesce((select string_agg(fk.rel || '.' || fk.conname || '[' || tg.tgenabled::text || ']', ', ') from fk join pg_trigger tg on tg.tgconstraint = fk.oid where tg.tgenabled <> 'O'), 'all enabled')
union all
select 10 + ord, 'A', 'INFO: ' || tbl || '.' || col, 'INFO',
       concat_ws(' | ', coalesce(typ, 'MISSING'), case when attnotnull then 'NOT NULL' else 'NULL' end, 'default=' || coalesce(dflt, 'none'), 'collation=' || coalesce(coll, '?'),
                 'FK: ' || coalesce((select fk_desc from fk_col f where f.ord = c.ord), case when c.ord = 0 then 'parent' else 'NONE' end),
                 'indexes: ' || coalesce((select string_agg(ic.relname, ',') from pg_index i join pg_class ic on ic.oid = i.indexrelid
                                          where i.indrelid = c.relid and c.attnum = any (i.indkey::int2[])), 'none'),
                 'other constraints: ' || coalesce((select string_agg(con.conname || '(' || con.contype::text || ')', ',') from pg_constraint con
                                                    where con.conrelid = c.relid and c.attnum = any (con.conkey) and con.contype <> 'f'), 'none'))
from col c
union all
select 30, 'A', 'INFO: FK fingerprint (md5 of every FK definition onto mfin.currency; identical before and after the migration)', 'INFO',
       coalesce((select md5(string_agg(rel || '.' || conname || '=' || def || '/' || convalidated, ';' order by rel, conname)) from fk), 'none')
union all
select 31, 'A', 'INFO: functions whose source names a currency column (plpgsql is not tracked by pg_depend; width change does not alter their text)', 'INFO',
       coalesce((select string_agg(distinct n.nspname || '.' || p.proname, ', ') from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                 where n.nspname in ('mfin', 'admin', 'druthion_test', 'public') and p.prosrc ~ '(functional|transaction|default|billing|cost)_currency_code|currency_code'), 'none')
union all
select 32, 'A', 'INFO: legal_entity_currency invariants of 20260923100000 (tells whether the reviewed migration or the draft created the table)', 'INFO',
       'one_functional_uq=' || (to_regclass('mfin.legal_entity_currency_one_functional_uq') is not null)
       || ' functional_active_chk=' || exists (select 1 from pg_constraint where conrelid = to_regclass('mfin.legal_entity_currency') and conname = 'legal_entity_currency_functional_active_chk')
       || ' fn_mfin_assert_functional_currency=' || exists (select 1 from pg_proc where proname = 'fn_mfin_assert_functional_currency')
union all
select 33, 'A', 'INFO: other currency-shaped columns that no FK binds to mfin.currency (not changed by this migration)', 'INFO',
       coalesce((select string_agg(n.nspname || '.' || c.relname || '.' || a.attname || '=' || format_type(a.atttypid, a.atttypmod), ', ' order by 1)
                 from pg_attribute a join pg_class c on c.oid = a.attrelid and c.relkind = 'r' join pg_namespace n on n.oid = c.relnamespace
                 where n.nspname in ('admin', 'mfin', 'wfo') and a.attname ~ 'currency' and a.attnum > 0 and not a.attisdropped
                   and not exists (select 1 from col x where x.relid = c.oid and x.attnum = a.attnum)
                   and not exists (select 1 from fk where fk.conrelid = c.oid and a.attnum = any (fk.conkey))), 'none')

-- ═════ B. Data in all 18 columns ═════
union all
select 40, 'B', 'mfin.currency: row count (baseline requires 0 -- a one-character code is not a currency)',
       case when (select s from st) = 'applied' then 'INFO' when (select rows_n from data where ord = 0) = 0 then 'PASS' else 'FAIL' end,
       coalesce((select 'rows=' || rows_n || ' distinct=' || distinct_n || ' values=' || coalesce(nullif(vals, ''), 'none') from data where ord = 0), 'n/a')
union all
select 41, 'B', 'every referencing column is NULL in every row while the parent is empty (baseline); no orphan and no non-ISO value in any state',
       case when (select count(*) from data) <> 18 then 'FAIL'
            when exists (select 1 from data where orphans <> 0 or non_iso <> 0) then 'FAIL'
            when (select s from st) = 'baseline' and exists (select 1 from data where ord > 0 and nonnull <> 0) then 'FAIL'
            else 'PASS' end,
       (select coalesce(sum(nonnull) filter (where ord > 0), 0) || ' non-NULL value(s), ' || coalesce(sum(orphans), 0) || ' orphan(s), '
               || coalesce(sum(non_iso), 0) || ' non-ISO value(s) across the 17 columns' from data)
union all
select 50 + ord, 'B', 'INFO: data ' || tbl || '.' || col || ' -- rows / non-NULL / distinct / values / orphans / not ^[A-Z]{3}$', 'INFO',
       rows_n || ' | ' || nonnull || ' | ' || distinct_n || ' | ' || coalesce(nullif(vals, ''), '-') || ' | ' || orphans || ' | ' || non_iso
       || case when ord > 0 and rows_n > 0 and nonnull = 0 then '  (FK satisfied by NULLs)'
               when ord > 0 and rows_n = 0 then '  (empty table)' else '' end
from data
union all
select 70, 'B', 'INFO: FKs not validated (NOT VALID: existing rows were never checked)', 'INFO',
       coalesce((select string_agg(rel || '.' || conname, ', ') from fk where not convalidated), 'none')

-- ═════ C. Currency master: what a (separate) seed would need ═════
union all
select 80, 'C', 'INFO: mfin.currency columns (type, nullability, default)', 'INFO',
       (select string_agg(col || ' ' || typ || case when attnotnull then ' NOT NULL' else '' end || coalesce(' default ' || dflt, ''), ', ') from ccols)
union all
select 81, 'C', 'INFO: NOT NULL columns without a default beyond the seeds/006 insert list (currency_code, currency_name, status, created_by, updated_by)', 'INFO',
       coalesce((select string_agg(col, ', ') from ccols where attnotnull and dflt is null
                 and col not in ('currency_code', 'currency_name', 'status', 'created_by', 'updated_by')), 'none -- the seeds/006 column list is sufficient')
union all
select 82, 'C', 'INFO: audit columns created_by / updated_by -- type and what they reference (the canonical actor is an administrator''s admin.app_user.auth_user_id, never an invented uuid)', 'INFO',
       coalesce((select string_agg(col || ' ' || typ || case when attnotnull then ' NOT NULL' else '' end, ', ') from ccols where col in ('created_by', 'updated_by')), 'absent')
       || ' | FKs: ' || coalesce((select string_agg(conname || ' ' || pg_get_constraintdef(pg_constraint.oid), '; ') from pg_constraint, cur
                                 where conrelid = cur.oid and contype = 'f'), 'none')
union all
select 83, 'C', 'INFO: status vocabulary (CHECK / enum labels) -- the RPC and seeds read status::text = ''ACTIVE''', 'INFO',
       coalesce((select string_agg(pg_get_constraintdef(pg_constraint.oid), '; ') from pg_constraint, cur where conrelid = cur.oid and contype = 'c'), 'no CHECK')
       || ' | type ' || coalesce((select typ from ccols where col = 'status'), 'absent')
       || coalesce(' | enum: ' || (select string_agg(e.enumlabel, ',' order by e.enumsortorder) from pg_enum e join pg_attribute a on a.atttypid = e.enumtypid, cur
                                   where a.attrelid = cur.oid and a.attname = 'status'), '')
union all
select 84, 'C', 'INFO: candidate audit identities -- active app_users with a linked auth identity holding ADMIN / PLATFORM_ADMINISTRATOR (user_id only)', 'INFO',
       coalesce((select string_agg(distinct au.user_id::text || '(' || r.role_code || ')', ', ')
                 from admin.app_user au join admin.user_role ur on ur.user_id = au.user_id and ur.status
                 join admin.role r on r.role_id = ur.role_id and r.role_code in ('ADMIN', 'PLATFORM_ADMINISTRATOR')
                 where au.status and au.auth_user_id is not null), 'none')
union all
select 85, 'C', 'INFO: WFO-10 readiness -- ACTIVE currencies (WFO-10 needs at least one; this migration seeds none)', 'INFO',
       case when (select s from st) <> 'applied' then 'blocked: currency_code is not character(3) yet'
            else coalesce((xpath('/row/c/text()', query_to_xml('select count(*) || '' ACTIVE: '' || coalesce(string_agg(currency_code::text, '','' order by currency_code), ''none'') as c from mfin.currency where status::text = ''ACTIVE''', false, true, '')))[1]::text, '?') end

-- ═════ D. Applying role / environment ═════
union all
select 90, 'D', 'applying role is a member of the owner of all 13 tables (ALTER TABLE / LOCK need it)',
       case when (select bool_and(pg_has_role(current_user, c.relowner, 'USAGE')) from pg_class c where c.oid in (select relid from col)) then 'PASS' else 'FAIL' end,
       'current_user=' || current_user || ' owners=' || coalesce((select string_agg(distinct pg_get_userbyid(c.relowner), ',') from pg_class c where c.oid in (select relid from col)), '?')
union all
select 91, 'D', 'server version >= 13', case when current_setting('server_version_num')::int >= 130000 then 'PASS' else 'FAIL' end, current_setting('server_version')
union all
select 92, 'D', 'INFO: next step', 'INFO',
       case (select s from st)
         when 'baseline' then 'apply 20260930195000_mfin_currency_code_foundation.sql, then run mfin_currency_code_foundation_verify.sql'
         when 'applied' then 'already applied: run mfin_currency_code_foundation_verify.sql; supply an ACTIVE currency (operator seed) before WFO-10'
         else 'MIXED state: do not apply; investigate' end
)
select c.seq, c.section, c.check_name, c.verdict, c.detail
from checks c
order by c.seq;

rollback;
