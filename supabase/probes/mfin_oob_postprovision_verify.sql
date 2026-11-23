-- ============================================================================
-- DB-3 POST-PROVISION VERIFICATION — READ ONLY.
--
-- Target: legal_entity c9dcbcb8-5811-4713-94cd-68c5570a392b (RBC-0001,
--         Red Bull Racing), organization 4, country pack US.
--
-- ⚠️ IT WRITES NOTHING. Every statement is a SELECT. Run it in the Supabase SQL
--    Editor as-is and paste the whole result back.
--
-- ⚠️ IT CHECKS AGAINST THE SPEC FUNCTIONS, NOT AGAINST NUMBERS I TYPED. Where a
--    count or an attribute is expected, the expectation is read from
--    fn_mfin_oob_*_spec() in the same database. A hardcoded "62" would pass
--    even if the spec and the data were both wrong in the same way.
--
-- Every row is (id, check_name, expected, actual, verdict, detail). `detail`
-- names the offending rows, so a FAIL explains itself without a second round
-- trip. Sort order is the id.
-- ============================================================================

with
t as (
  select 'c9dcbcb8-5811-4713-94cd-68c5570a392b'::uuid as le_id,
         4::bigint                                    as org_id,
         'SIMPLE-IT-CONSULTING'::text                 as coa_code,
         'US'::text                                   as country_code
),
le as (select l.* from druthion_test.legal_entity l, t where l.id = t.le_id),
coa as (
  select c.* from druthion_test.chart_of_accounts c, t
  where c.legal_entity_id = t.le_id and c.coa_code::text = t.coa_code
),
t0 as (select min(created_at) as at from coa),
acc  as (select a.* from druthion_test.account a join coa on a.chart_of_accounts_id = coa.id),
spec as (select * from druthion_test.fn_mfin_oob_account_spec()),
si   as (select s.* from druthion_test.service_item s join coa on s.chart_of_accounts_id = coa.id),
si_spec as (select * from druthion_test.fn_mfin_oob_service_item_spec()),
pt   as (select p.* from druthion_test.payment_term p, t where p.organization_id = t.org_id),
pt_spec as (select * from druthion_test.fn_mfin_oob_payment_term_spec()),
cv_spec as (
  -- ⚠️ `s.*`, not `*`: `t` is joined only for the country filter, and `select *`
  --    would drag t.country_code in beside the spec's own, making every later
  --    reference to country_code ambiguous.
  select s.* from druthion_test.fn_mfin_oob_code_value_spec() s, t
  where s.country_code is null or upper(s.country_code) = upper(t.country_code)
),
cl_spec as (select distinct list_code, list_name from druthion_test.fn_mfin_oob_code_value_spec()),
cl   as (select * from druthion_test.code_list),
cv   as (
  select v.*, l.list_code::text as list_code
  from druthion_test.code_value v
  join druthion_test.code_list l on l.id = v.code_list_id, t
  where v.organization_id = t.org_id
),
us_country as (select c.country_id from druthion_test.country c, t where c.country_code::text = t.country_code),
lec  as (select c.* from druthion_test.legal_entity_currency c, t where c.legal_entity_id = t.le_id),
ds   as (select d.* from druthion_test.document_sequence d, t where d.legal_entity_id = t.le_id),
ds_spec as (select * from druthion_test.fn_mfin_oob_document_type_spec()),
fy   as (
  select f.id from druthion_test.fiscal_year f
  join druthion_test.fiscal_calendar fc on fc.id = f.fiscal_calendar_id, t
  where fc.legal_entity_id = t.le_id
),

-- ── derived difference sets ────────────────────────────────────────────────
acc_missing as (select s.account_code from spec s where not exists (select 1 from acc a where a.account_code::text = s.account_code)),
acc_extra   as (select a.account_code::text as account_code from acc a where not exists (select 1 from spec s where s.account_code = a.account_code::text)),
acc_bad as (
  select a.account_code::text as code, string_agg(v.f, ', ' order by v.f) as fields
  from acc a
  join spec s on s.account_code = a.account_code::text
  cross join lateral (values
    ('account_type_code',       a.account_type_code::text     is distinct from s.account_type_code),
    ('normal_balance_code',     a.normal_balance_code::text   is distinct from s.normal_balance_code),
    ('account_name',            a.account_name::text          is distinct from s.account_name),
    ('allow_posting',           a.allow_posting               is distinct from s.allow_posting),
    ('allow_manual_posting',    a.allow_manual_posting        is distinct from s.allow_manual_posting),
    ('control_account',         a.control_account             is distinct from s.control_account),
    ('customer_required',       a.customer_required           is distinct from s.customer_required),
    ('vendor_required',         a.vendor_required             is distinct from s.vendor_required),
    ('project_required',        a.project_required            is distinct from s.project_required),
    ('department_required',     a.department_required         is distinct from s.department_required),
    ('resource_required',       a.resource_required           is distinct from s.resource_required),
    ('tax_code_required',       a.tax_code_required           is distinct from s.tax_code_required),
    ('reconciliation_required', a.reconciliation_required     is distinct from s.reconciliation_required)
  ) as v(f, bad)
  where v.bad
  group by a.account_code
),
acc_parent_bad as (
  select a.account_code::text as code,
         coalesce(p.account_code::text, '<none>') as got,
         coalesce(s.parent_code, '<none>')        as want
  from acc a
  join spec s on s.account_code = a.account_code::text
  left join druthion_test.account p on p.id = a.parent_account_id
  where coalesce(p.account_code::text, '') is distinct from coalesce(s.parent_code, '')
),
si_missing as (select s.item_code from si_spec s where not exists (select 1 from si i where upper(i.item_code) = upper(s.item_code))),
si_bad as (
  select i.item_code as code, string_agg(v.f, ', ' order by v.f) as fields
  from si i
  join si_spec s on upper(i.item_code) = upper(s.item_code)
  left join druthion_test.account rev  on rev.id  = i.default_revenue_account_id
  left join druthion_test.account cogs on cogs.id = i.default_cogs_account_id
  cross join lateral (values
    ('item_name',          i.item_name           is distinct from s.item_name),
    ('unit_code',          i.unit_code           is distinct from s.unit_code),
    ('billing_model_code', i.billing_model_code  is distinct from s.billing_model_code),
    ('project_required',   i.project_required    is distinct from s.project_required),
    ('revenue_account',    rev.account_code::text  is distinct from s.revenue_code),
    ('cogs_account',       cogs.account_code::text is distinct from s.cogs_code)
  ) as v(f, bad)
  where v.bad
  group by i.item_code
),
si_offchart as (
  select i.item_code
  from si i
  left join druthion_test.account rev  on rev.id  = i.default_revenue_account_id
  left join druthion_test.account cogs on cogs.id = i.default_cogs_account_id
  where rev.chart_of_accounts_id is distinct from i.chart_of_accounts_id
     or cogs.chart_of_accounts_id is distinct from i.chart_of_accounts_id
),
pt_missing as (select s.term_code from pt_spec s where not exists (select 1 from pt p where upper(p.term_code::text) = upper(s.term_code))),
pt_bad as (
  select p.term_code::text as code, p.due_days::text as got, s.due_days::text as want
  from pt p join pt_spec s on upper(p.term_code::text) = upper(s.term_code)
  where p.due_days is distinct from s.due_days
),
cl_missing as (select s.list_code from cl_spec s where not exists (select 1 from cl c where upper(c.list_code::text) = upper(s.list_code))),
cv_missing as (
  select s.list_code || '/' || s.value_code as code
  from cv_spec s
  where not exists (
    select 1 from cv v
    where upper(v.list_code) = upper(s.list_code) and upper(v.value_code::text) = upper(s.value_code))
),
cv_bad as (
  select v.list_code || '/' || v.value_code::text as code, string_agg(x.f, ', ' order by x.f) as fields
  from cv v
  join cv_spec s on upper(v.list_code) = upper(s.list_code) and upper(v.value_code::text) = upper(s.value_code)
  cross join lateral (values
    ('value_label',   v.value_label::text is distinct from s.value_label),
    ('display_order', v.display_order     is distinct from s.display_order),
    ('country_id',    v.country_id is distinct from (case when s.country_code is null then null else (select country_id from us_country) end))
  ) as x(f, bad)
  where x.bad
  group by v.list_code, v.value_code
),
cv_extra_lists as (
  -- code_value rows this organization holds in a SPEC list that the spec does
  -- not name: evidence of a second source writing into the same lists.
  select v.list_code || '/' || v.value_code::text as code
  from cv v
  where upper(v.list_code) in (select upper(list_code) from cl_spec)
    and not exists (select 1 from cv_spec s
                    where upper(s.list_code) = upper(v.list_code)
                      and upper(s.value_code) = upper(v.value_code::text))
),
ds_expected as (select f.id as fy_id, s.document_type_code, s.prefix from fy f cross join ds_spec s),
ds_missing as (
  select e.document_type_code
  from ds_expected e
  where not exists (select 1 from ds d where d.fiscal_year_id = e.fy_id and d.document_type_code::text = e.document_type_code)
),
ds_noncanonical as (select distinct d.document_type_code::text as code from ds d where d.document_type_code::text not in (select document_type_code from ds_spec)),
ds_dupes as (
  select d.document_type_code::text as code, count(*) as n
  from ds d group by d.fiscal_year_id, d.document_type_code having count(*) > 1
),

-- ── who wrote it, and when ─────────────────────────────────────────────────
prov_rows as (
              select 'chart_of_accounts'::text as src, c.created_at, c.created_by, c.updated_by from coa c
    union all select 'account',               a.created_at, a.created_by, a.updated_by from acc a
    union all select 'service_item',          i.created_at, i.created_by, i.updated_by from si i
    union all select 'legal_entity_currency', c.created_at, c.created_by, c.updated_by from lec c
    union all select 'payment_term',          p.created_at, p.created_by, p.updated_by from pt p
              where p.created_at >= (select at from t0) - interval '1 minute'
    union all select 'code_value',            v.created_at, v.created_by, v.updated_by from cv v
              where v.created_at >= (select at from t0) - interval '1 minute'
    union all select 'code_list',             c.created_at, c.created_by, c.updated_by from cl c
              where c.created_at >= (select at from t0) - interval '1 minute'
    union all select 'document_sequence',     d.created_at, d.created_by, d.updated_by from ds d
              where d.created_at >= (select at from t0) - interval '1 minute'
),
actors as (select distinct created_by from prov_rows),

-- ── cross-entity / cross-organization leakage in the provisioning window ───
win as (select (select at from t0) - interval '1 minute' as lo, (select at from t0) + interval '30 minutes' as hi),
leak as (
              select 'chart_of_accounts'::text as src, c.id::text as row_id
              from druthion_test.chart_of_accounts c, t, win
              where c.created_at between win.lo and win.hi and c.legal_entity_id <> t.le_id
    union all select 'service_item', s.id::text
              from druthion_test.service_item s, win
              where s.created_at between win.lo and win.hi
                and s.chart_of_accounts_id not in (select id from coa)
    union all select 'legal_entity_currency', c.id::text
              from druthion_test.legal_entity_currency c, t, win
              where c.created_at between win.lo and win.hi and c.legal_entity_id <> t.le_id
    union all select 'document_sequence', d.id::text
              from druthion_test.document_sequence d, t, win
              where d.created_at between win.lo and win.hi and d.legal_entity_id <> t.le_id
    union all select 'payment_term', p.id::text
              from druthion_test.payment_term p, t, win
              where p.created_at between win.lo and win.hi and p.organization_id <> t.org_id
    union all select 'code_value', v.id::text
              from druthion_test.code_value v, t, win
              where v.created_at between win.lo and win.hi and v.organization_id <> t.org_id
    union all select 'account', a.id::text
              from druthion_test.account a, win
              where a.created_at between win.lo and win.hi
                and a.chart_of_accounts_id not in (select id from coa)
),

-- ── a second SIMPLE-IT-CONSULTING chart anywhere ───────────────────────────
dupe_charts as (
  select c.legal_entity_id, count(*) as n
  from druthion_test.chart_of_accounts c, t
  where c.coa_code::text = t.coa_code
  group by c.legal_entity_id
),

-- ── tax: nothing should have been written ──────────────────────────────────
tax_tables as (
  select c.relname::text as tbl,
         (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from druthion_test.%I', c.relname), false, true, '')))[1]::text::bigint as n
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'druthion_test' and c.relkind = 'r' and c.relname::text like 'tax%'
),

checks(id, check_name, expected, actual, detail) as (
  select 1, 'Chart of accounts SIMPLE-IT-CONSULTING exists for the target entity',
         '1', (select count(*)::text from coa),
         (select coalesce(string_agg(id::text || ' ' || coa_name::text, '; '), '—') from coa)

  union all select 2, 'Chart belongs to organization 4 and to the target legal entity',
         '4 / c9dcbcb8-5811-4713-94cd-68c5570a392b',
         (select coalesce(string_agg(c.organization_id::text || ' / ' || c.legal_entity_id::text, '; '), '—') from coa c),
         (select coalesce(string_agg(legal_entity_code::text || ' ' || legal_name::text, '; '), '—') from le)

  union all select 3, 'Account count equals the spec',
         (select count(*)::text from spec), (select count(*)::text from acc), '—'

  union all select 4, 'No spec account is missing',
         '0', (select count(*)::text from acc_missing),
         (select coalesce(string_agg(account_code, ', '), '—') from acc_missing)

  union all select 5, 'No account in the chart is outside the spec',
         '0', (select count(*)::text from acc_extra),
         (select coalesce(string_agg(account_code, ', '), '—') from acc_extra)

  union all select 6, 'Account attributes and all nine flags match the spec',
         '0', (select count(*)::text from acc_bad),
         (select coalesce(string_agg(code || ' [' || fields || ']', '; '), '—') from acc_bad)

  union all select 7, 'Parent wiring matches the spec',
         '0', (select count(*)::text from acc_parent_bad),
         (select coalesce(string_agg(code || ' got=' || got || ' want=' || want, '; '), '—') from acc_parent_bad)

  union all select 8, 'No account is non-postable yet manually postable',
         '0', (select count(*)::text from acc where not allow_posting and allow_manual_posting),
         (select coalesce(string_agg(account_code::text, ', '), '—') from acc where not allow_posting and allow_manual_posting)

  union all select 9, 'Control accounts are exactly the spec control accounts, and none is manually postable',
         (select coalesce(string_agg(account_code, ', ' order by account_code), '—') from spec where control_account),
         (select coalesce(string_agg(account_code::text, ', ' order by account_code::text), '—') from acc where control_account),
         (select coalesce(string_agg(account_code::text, ', '), 'none manually postable — correct') from acc where control_account and allow_manual_posting)

  union all select 10, 'No duplicate account code in the chart',
         '0', (select coalesce(count(*)::text, '0') from (select account_code from acc group by account_code having count(*) > 1) d), '—'

  union all select 11, 'All seven spec payment terms exist for organization 4',
         (select count(*)::text from pt_spec), (select count(*)::text from pt p join pt_spec s on upper(p.term_code::text) = upper(s.term_code)),
         (select coalesce(string_agg(term_code, ', '), 'none missing') from pt_missing)

  union all select 12, 'Payment term due_days match the spec',
         '0', (select count(*)::text from pt_bad),
         (select coalesce(string_agg(code || ' got=' || got || ' want=' || want, '; '), '—') from pt_bad)

  union all select 13, 'Payment terms that pre-existed this run (idempotent skips)',
         'the run reported 6 created of 7', 
         (select count(*)::text from pt p join pt_spec s on upper(p.term_code::text) = upper(s.term_code) where p.created_at < (select at from t0) - interval '1 minute'),
         (select coalesce(string_agg(p.term_code::text || ' @' || p.created_at::text, '; '), '—')
          from pt p join pt_spec s on upper(p.term_code::text) = upper(s.term_code)
          where p.created_at < (select at from t0) - interval '1 minute')

  union all select 14, 'Service item count in this chart equals the spec',
         (select count(*)::text from si_spec), (select count(*)::text from si),
         (select coalesce(string_agg(item_code, ', '), 'none missing') from si_missing)

  union all select 15, 'Service item attributes and account mapping match the spec',
         '0', (select count(*)::text from si_bad),
         (select coalesce(string_agg(code || ' [' || fields || ']', '; '), '—') from si_bad)

  union all select 16, 'No service item points at an account outside its own chart',
         '0', (select count(*)::text from si_offchart),
         (select coalesce(string_agg(item_code, ', '), '—') from si_offchart)

  union all select 17, 'All spec code lists exist',
         (select count(*)::text from cl_spec),
         (select count(*)::text from cl c join cl_spec s on upper(c.list_code::text) = upper(s.list_code)),
         (select coalesce(string_agg(list_code, ', '), 'none missing') from cl_missing)

  union all select 18, 'All spec code values for the US pack exist for organization 4',
         (select count(*)::text from cv_spec),
         (select count(*)::text from cv v join cv_spec s on upper(v.list_code) = upper(s.list_code) and upper(v.value_code::text) = upper(s.value_code)),
         (select coalesce(string_agg(code, ', '), 'none missing') from cv_missing)

  union all select 19, 'Code value labels, ordering and country_id match the spec',
         '0', (select count(*)::text from cv_bad),
         (select coalesce(string_agg(code || ' [' || fields || ']', '; '), '—') from cv_bad)

  union all select 20, 'No code value in a spec list that the spec does not name',
         '0', (select count(*)::text from cv_extra_lists),
         (select coalesce(string_agg(code, ', '), '—') from cv_extra_lists)

  union all select 21, 'Legal entity currency rows for the target entity',
         '1', (select count(*)::text from lec),
         (select coalesce(string_agg(currency_code::text || ' functional=' || is_functional::text || ' ' || status::text, '; '), '—') from lec)

  union all select 22, 'The functional currency row matches legal_entity.functional_currency_code',
         (select coalesce(functional_currency_code::text, '—') from le),
         (select coalesce(string_agg(currency_code::text, ', '), '—') from lec where is_functional),
         (select 'functional rows: ' || count(*)::text from lec where is_functional)

  union all select 23, 'Document sequences: one per canonical type per fiscal year',
         ((select count(*) from fy) * (select count(*) from ds_spec))::text,
         (select count(*)::text from ds d where d.document_type_code::text in (select document_type_code from ds_spec)),
         (select coalesce(string_agg(document_type_code, ', '), 'none missing') from ds_missing)

  union all select 24, 'No document sequence outside the four canonical types',
         '0', (select count(*)::text from ds_noncanonical),
         (select coalesce(string_agg(code, ', '), '—') from ds_noncanonical)

  union all select 25, 'No duplicate sequence for a (type, fiscal year)',
         '0', (select count(*)::text from ds_dupes),
         (select coalesce(string_agg(code || ' x' || n::text, '; '), '—') from ds_dupes)

  union all select 26, 'Document sequences pre-existed this run (explains document_sequences_created = 0)',
         'all of them', 
         (select count(*)::text from ds d where d.created_at < (select at from t0) - interval '1 minute'),
         (select coalesce(string_agg(d.document_type_code::text || ' prefix=' || coalesce(d.prefix::text,'<null>') || ' next=' || d.next_number::text || ' @' || d.created_at::text, '; ' order by d.document_type_code::text), '—') from ds d)

  union all select 27, 'Exactly one audit actor wrote everything, and created_by = updated_by',
         '1', (select count(*)::text from actors),
         (select coalesce(string_agg(distinct created_by::text, ', '), '—') from prov_rows)
         || ' | rows where created_by <> updated_by: '
         || (select count(*)::text from prov_rows where created_by is distinct from updated_by)

  union all select 28, 'The actor is an active app_user of organization 4',
         'true', 
         (select coalesce(string_agg((au.organization_id = 4 and au.status)::text, ', '), 'NO MATCHING app_user')
          from druthion_test.app_user au where au.auth_user_id in (select created_by from actors)),
         (select coalesce(string_agg('user_id=' || au.user_id::text || ' org=' || au.organization_id::text || ' active=' || au.status::text, '; '), '—')
          from druthion_test.app_user au where au.auth_user_id in (select created_by from actors))

  union all select 29, 'Nothing was written under another legal entity or another organization',
         '0', (select count(*)::text from leak),
         (select coalesce(string_agg(src || ':' || row_id, '; '), '—') from leak)

  union all select 30, 'Only one SIMPLE-IT-CONSULTING chart exists per legal entity',
         '0', (select coalesce(count(*)::text, '0') from dupe_charts where n > 1),
         (select coalesce(string_agg(legal_entity_id::text || ' x' || n::text, '; '), '—') from dupe_charts)

  union all select 31, 'The second invocation wrote nothing: no provisioned row was created after the first run settled',
         '0', (select count(*)::text from prov_rows where created_at > (select at from t0) + interval '2 minutes'),
         'first row ' || (select coalesce(min(created_at)::text, '—') from prov_rows)
         || ' | last row ' || (select coalesce(max(created_at)::text, '—') from prov_rows)
         || ' | span ' || (select coalesce((max(created_at) - min(created_at))::text, '—') from prov_rows)

  union all select 32, 'No tax rows were written (the tax pack is BLOCKED by design)',
         'every tax* table unchanged',
         (select coalesce(string_agg(tbl || '=' || n::text, ', '), 'no tax* table exists in druthion_test')  from tax_tables),
         'the provisioning function contains no INSERT into any tax table; this reports the live counts so the claim is checkable'

  union all select 33, 'Row counts created by this run, by table',
         'chart 1, accounts = spec, items = spec, currency 1',
         (select coalesce(string_agg(src || '=' || n::text, ', ' order by src), '—')
          from (select src, count(*) as n from prov_rows group by src) x),
         'counts here include only rows created inside the provisioning window for org-wide tables'
)
select id,
       check_name,
       expected,
       actual,
       case
         when id in (2)  then case when actual = expected then 'PASS' else 'REVIEW' end
         when id in (9, 13, 22, 26, 32, 33) then 'REVIEW'
         when actual = expected then 'PASS'
         else 'FAIL'
       end as verdict,
       detail
from checks
order by id;
