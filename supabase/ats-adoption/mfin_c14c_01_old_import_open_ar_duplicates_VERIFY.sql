-- Read-only verify for mfin_c14c_01_old_import_open_ar_duplicates_PROPOSED.sql. Selects only; runs before or after applying.

-- 1. The old core's state, and whether C14's staged copy still matches it (expect in_sync = true both before and
--    after C14c). state: 'before C14c' = md5 f61d6b75…, 'C14c applied' = md5 d22a3751…, anything else is drift.
select md5(c.prosrc) as core_md5,
       case md5(c.prosrc) when 'f61d6b75ba004274262b1d598fc033b8' then 'before C14c'
                          when 'd22a3751951f783f201861ba5da83e3f' then 'C14c applied' else 'unknown (drift)' end as state,
       s.prosrc = (with recursive patch as (
                      select 0 as ord, c.prosrc as src
                      union all
                      select k.ord, replace(p.src, k.old_text, k.new_text)
                      from patch p join mfin.fn_mfin_import_center_core_patch() k on k.ord = p.ord + 1)
                    select src from patch order by ord desc limit 1) as c14_copy_in_sync
from pg_proc c, pg_proc s
where c.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure
  and s.oid = 'mfin.fn_mfin_import_stage_core(text,text,jsonb,boolean)'::regprocedure;

-- 2. DUPLICATE OPENING AR INVOICES ALREADY IN THE DATABASE, every organization: two or more non-void invoices of
--    the same customer whose opening-balance line carries the same reference, ignoring letter case and the
--    " (dated YYYY-MM-DD)" suffix (the rule C14 / C14c enforce from now on). Summary first, then every invoice.
with lines as (
  select i.id as invoice_id, i.organization_id, i.customer_id, l.description,
         upper(regexp_replace(substr(l.description, length('Opening balance — ') + 1), ' \(dated \d{4}-\d{2}-\d{2}\)$', '')) as ref_key
  from mfin.ar_invoice i join mfin.ar_invoice_line l on l.ar_invoice_id = i.id
  where l.description like 'Opening balance — %' and i.status_code is distinct from 'VOID'
),
dup as (select organization_id, customer_id, ref_key from lines group by 1, 2, 3 having count(distinct invoice_id) > 1)
select d.organization_id, count(*) as duplicate_groups, sum(n) as invoices_involved
from (select l.organization_id, l.customer_id, l.ref_key, count(distinct l.invoice_id) as n
      from lines l join dup using (organization_id, customer_id, ref_key) group by 1, 2, 3) d
group by 1 order by 1;

with lines as (
  select i.id as invoice_id, i.organization_id, i.customer_id, l.description,
         upper(regexp_replace(substr(l.description, length('Opening balance — ') + 1), ' \(dated \d{4}-\d{2}-\d{2}\)$', '')) as ref_key
  from mfin.ar_invoice i join mfin.ar_invoice_line l on l.ar_invoice_id = i.id
  where l.description like 'Opening balance — %' and i.status_code is distinct from 'VOID'
),
dup as (select organization_id, customer_id, ref_key from lines group by 1, 2, 3 having count(distinct invoice_id) > 1)
select l.organization_id, to_jsonb(c) ->> 'customer_code' as customer_code, to_jsonb(c) ->> 'customer_name' as customer_name,
       l.ref_key as reference, l.invoice_id, to_jsonb(i) ->> 'internal_document_number' as invoice_number,
       i.invoice_date, to_jsonb(i) ->> 'total_txn_amount' as total_amount, i.outstanding_txn_amount,
       i.status_code, to_jsonb(i) ->> 'created_at' as created_at, l.description
from lines l
join dup using (organization_id, customer_id, ref_key)
join mfin.ar_invoice i on i.id = l.invoice_id
left join mfin.customer c on c.id = l.customer_id
order by l.organization_id, customer_code, l.ref_key, created_at, l.invoice_id;
