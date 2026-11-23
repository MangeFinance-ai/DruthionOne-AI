-- ═══════════════════════════════════════════════════════════════════════════════
-- MFIN CURRENCY CODE FOUNDATION -- VERIFY (READ-ONLY)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- After 20260930195000_mfin_currency_code_foundation.sql: mfin.currency.currency_code and
-- all 17 referencing columns are character(3), every one of the 17 foreign keys is still
-- there (single-column, onto currency_code, RI triggers enabled), and the stored data is
-- ISO-shaped and orphan-free. PASS / FAIL / INFO. Any FAIL = not in the accepted state.
--
-- ⚠️ READ-ONLY. Shows currency codes and counts only.
--
--   \i supabase/probes/mfin_currency_code_foundation_verify.sql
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
  select t.ord, t.tbl, t.col, c.oid as relid, a.attnum, a.atttypid, a.atttypmod, format_type(a.atttypid, a.atttypmod) as typ
  from target t
  left join pg_class c on c.oid = to_regclass('mfin.' || quote_ident(t.tbl))
  left join pg_attribute a on a.attrelid = c.oid and a.attname = t.col and not a.attisdropped
),
fk as (
  select con.oid, con.conname, con.conrelid, con.conrelid::regclass::text as rel, con.conkey, con.confkey, con.convalidated,
         con.confdeltype, con.confupdtype, con.confmatchtype, con.condeferrable, con.condeferred, pg_get_constraintdef(con.oid) as def
  from pg_constraint con, cur where con.contype = 'f' and con.confrelid = cur.oid
),
fk_col as (
  select c.ord, c.tbl, c.col,
         (select count(*) from fk where fk.conrelid = c.relid and fk.conkey = array[c.attnum]::int2[]
            and fk.confkey = array[(select attnum from pg_attribute, cur where attrelid = cur.oid and attname = 'currency_code')]::int2[]) as n_fk
  from col c where c.ord > 0
),
dq as (
  select c.ord, c.tbl, c.col,
         case when c.attnum is null then null else
           (xpath('/row/v/text()', query_to_xml(format(
             'select count(%2$I) || ''|'' || count(*) filter (where %2$I is not null and %2$I::text !~ ''^[A-Z]{3}$'') || ''|'' || '
             || case when c.ord = 0 then '''0''' else
                  format('(select count(*) from mfin.%1$I x where x.%2$I is not null and not exists (select 1 from mfin.currency p where p.currency_code = x.%2$I))', c.tbl, c.col) end
             || ' as v from mfin.%1$I', c.tbl, c.col), false, true, '')))[1]::text end as v
  from col c
),
data as (
  select ord, tbl, col, split_part(v, '|', 1)::bigint as nonnull, split_part(v, '|', 2)::bigint as non_iso, split_part(v, '|', 3)::bigint as orphans
  from dq where v is not null
),
checks(seq, check_name, verdict, detail) as (
select 1, 'mfin.currency.currency_code is character(3) NOT NULL and the table''s only key is PRIMARY KEY (currency_code)',
       case when exists (select 1 from col where ord = 0 and typ = 'character(3)')
             and exists (select 1 from pg_attribute, cur where attrelid = cur.oid and attname = 'currency_code' and attnotnull)
             and (select count(*) from pg_constraint, cur where conrelid = cur.oid and contype in ('p', 'u')) = 1
             and exists (select 1 from pg_constraint, cur where conrelid = cur.oid and contype = 'p' and pg_get_constraintdef(pg_constraint.oid) = 'PRIMARY KEY (currency_code)')
            then 'PASS' else 'FAIL' end,
       coalesce((select typ from col where ord = 0), 'MISSING')
union all
select 2, 'all 17 referencing columns are character(3)',
       case when (select count(*) from col where ord > 0 and typ = 'character(3)') = 17 then 'PASS' else 'FAIL' end,
       coalesce((select string_agg(tbl || '.' || col || '=' || coalesce(typ, 'MISSING'), ', ' order by ord) from col where ord > 0 and typ is distinct from 'character(3)'), 'all character(3)')
union all
select 3, 'each of the 17 columns carries exactly one single-column FK onto mfin.currency(currency_code)',
       case when (select count(*) from fk_col where n_fk = 1) = 17 then 'PASS' else 'FAIL' end,
       coalesce((select string_agg(tbl || '.' || col || '=' || n_fk, ', ') from fk_col where n_fk <> 1), '17 of 17')
union all
select 4, 'no other foreign key references mfin.currency (WFO-10''s wfo.wfo_employee_compensation FK is the one accepted addition)',
       case when (select count(*) from fk) = 17 + case when exists (select 1 from fk where rel = 'wfo.wfo_employee_compensation') then 1 else 0 end then 'PASS' else 'FAIL' end,
       (select count(*) || ' FK(s)' from fk)
union all
select 5, 'every column referencing mfin.currency (any schema) has the parent''s exact type',
       case when not exists (select 1 from fk join pg_attribute a on a.attrelid = fk.conrelid and a.attnum = fk.conkey[1], col p
                             where p.ord = 0 and (a.atttypid, a.atttypmod) is distinct from (p.atttypid, p.atttypmod)) then 'PASS' else 'FAIL' end,
       coalesce((select string_agg(fk.rel || '.' || a.attname || '=' || format_type(a.atttypid, a.atttypmod), ', ')
                 from fk join pg_attribute a on a.attrelid = fk.conrelid and a.attnum = fk.conkey[1], col p
                 where p.ord = 0 and (a.atttypid, a.atttypmod) is distinct from (p.atttypid, p.atttypmod)), 'none differ')
union all
select 6, 'every RI trigger of the currency FKs is enabled',
       case when not exists (select 1 from fk join pg_trigger tg on tg.tgconstraint = fk.oid where tg.tgenabled <> 'O')
             and (select count(*) from fk join pg_trigger tg on tg.tgconstraint = fk.oid) = 4 * (select count(*) from fk) then 'PASS' else 'FAIL' end,
       (select count(*) || ' RI triggers' from fk join pg_trigger tg on tg.tgconstraint = fk.oid)
union all
select 7, 'no character(1) currency column remains anywhere in admin / mfin / wfo',
       case when not exists (select 1 from pg_attribute a join pg_class c on c.oid = a.attrelid and c.relkind = 'r' join pg_namespace n on n.oid = c.relnamespace
                             where n.nspname in ('admin', 'mfin', 'wfo') and a.attname ~ 'currency_code' and a.attnum > 0 and not a.attisdropped
                               and a.atttypid = 'bpchar'::regtype and a.atttypmod = 5) then 'PASS' else 'FAIL' end, ''
union all
select 8, 'DATA: every stored currency code (18 columns) is three upper-case letters',
       case when (select count(*) from data) = 18 and not exists (select 1 from data where non_iso <> 0) then 'PASS' else 'FAIL' end,
       coalesce((select string_agg(tbl || '.' || col || '=' || non_iso, ', ') from data where non_iso <> 0), '0 non-ISO values')
union all
select 9, 'DATA: no orphan -- every non-NULL code in the 17 columns exists in mfin.currency (NOT VALID FKs included)',
       case when (select count(*) from data) = 18 and not exists (select 1 from data where orphans <> 0) then 'PASS' else 'FAIL' end,
       coalesce((select string_agg(tbl || '.' || col || '=' || orphans, ', ') from data where orphans <> 0), '0 orphans')
union all
select 10, 'INFO: foreign keys onto mfin.currency -- name [ON DELETE / ON UPDATE / MATCH / deferrable / validated]', 'INFO',
       (select string_agg(rel || '.' || conname || ' [' || confdeltype::text || '/' || confupdtype::text || '/' || confmatchtype::text || '/'
                          || case when condeferrable then case when condeferred then 'DI' else 'D' end else 'N' end || '/' || case when convalidated then 'valid' else 'NOT VALID' end || ']',
                          ', ' order by rel, conname) from fk)
union all
select 11, 'INFO: FK fingerprint (md5; equals the preflight''s row 30 when semantics were preserved)', 'INFO',
       (select md5(string_agg(rel || '.' || conname || '=' || def || '/' || convalidated, ';' order by rel, conname)) from fk
        where rel <> 'wfo.wfo_employee_compensation')
union all
select 12, 'INFO: currency master -- rows / ACTIVE codes (WFO-10 needs at least one ACTIVE row; seeding is a separate operator step)', 'INFO',
       coalesce((xpath('/row/c/text()', query_to_xml('select count(*) || '' row(s); ACTIVE: '' || coalesce(string_agg(currency_code::text, '','' order by currency_code) filter (where status::text = ''ACTIVE''), ''none'') as c from mfin.currency', false, true, '')))[1]::text, 'n/a')
union all
select 13, 'INFO: non-NULL codes per column', 'INFO',
       (select string_agg(tbl || '.' || col || '=' || nonnull, ', ' order by ord) from data where nonnull > 0)
)
select c.seq, c.check_name, c.verdict, coalesce(c.detail, '') as detail
from checks c
order by c.seq;

rollback;
