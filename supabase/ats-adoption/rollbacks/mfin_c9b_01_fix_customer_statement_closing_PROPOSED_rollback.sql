-- Rollback for mfin_c9b_01_fix_customer_statement_closing_PROPOSED.sql
--
-- Restores fn_mfin_customer_statement to C4's body exactly (md5(prosrc)
-- c9966db340f2ecf2ac443cd7f12640e9), copied byte-for-byte from
-- mfin_p4_01_customer_statement_PROPOSED.sql. That includes C4's
-- closingBalance defect (max running balance); restoring it is the point of
-- a rollback. Refuses unless the live body is C9b's, so it can never
-- overwrite some other version. CREATE OR REPLACE keeps the comment and grants.
begin;

do $$
declare v_md5 text;
begin
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_customer_statement';
  if v_md5 is distinct from 'cd6ee27d18e1a4958924d0d9d2443026' then
    raise exception 'C9b rollback preflight: the live fn_mfin_customer_statement body (md5 %) is not C9b''s (cd6ee27d18e1a4958924d0d9d2443026). Nothing was changed.', v_md5;
  end if;
end $$;

create or replace function mfin.fn_mfin_customer_statement(
  p_customer_id uuid,
  p_date_from   date default null,
  p_date_to     date default current_date
)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_cust_org bigint;
  v_cust_name text;
  v_ccy text;
  v_from date;
  v_opening numeric;
  v_lines jsonb;
  v_closing numeric;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_MI_STATEMENT');

  select c.organization_id, c.customer_name into v_cust_org, v_cust_name
  from mfin.customer c where c.id = p_customer_id;
  if v_cust_org is null then
    raise exception 'Unknown customer.' using errcode = 'foreign_key_violation';
  end if;
  if v_cust_org <> v_org then
    raise exception 'That customer does not belong to the current organization.' using errcode = '42501';
  end if;

  select i.transaction_currency_code into v_ccy
  from mfin.ar_invoice i where i.customer_id = p_customer_id order by i.invoice_date desc limit 1;

  v_from := coalesce(p_date_from, '1900-01-01'::date);

  select coalesce(sum(x.debit - x.credit), 0) into v_opening
  from (
    select i.total_txn_amount as debit, 0::numeric as credit
    from mfin.ar_invoice i where i.customer_id = p_customer_id and i.status = 'ACTIVE' and i.status_code = 'POSTED'
      and i.invoice_date < v_from
    union all
    select 0, cn.total_txn_amount from mfin.ar_credit_note cn
    where cn.customer_id = p_customer_id and cn.status = 'ACTIVE' and cn.status_code = 'POSTED' and cn.credit_date < v_from
    union all
    select 0, ra.allocated_txn_amount from mfin.receipt_allocation ra join mfin.receipt r on r.id = ra.receipt_id
    where r.customer_id = p_customer_id and ra.status = 'ACTIVE' and r.status = 'ACTIVE' and r.receipt_date < v_from
  ) x;

  with lines as (
    select i.invoice_date as doc_date, 'INVOICE'::text as doc_type, i.invoice_number as doc_number,
           i.total_txn_amount as debit, 0::numeric as credit
    from mfin.ar_invoice i where i.customer_id = p_customer_id and i.status = 'ACTIVE' and i.status_code = 'POSTED'
      and i.invoice_date between v_from and p_date_to
    union all
    select cn.credit_date, 'CREDIT_NOTE', cn.credit_note_number, 0, cn.total_txn_amount
    from mfin.ar_credit_note cn where cn.customer_id = p_customer_id and cn.status = 'ACTIVE' and cn.status_code = 'POSTED'
      and cn.credit_date between v_from and p_date_to
    union all
    select r.receipt_date, 'RECEIPT', r.receipt_number, 0, ra.allocated_txn_amount
    from mfin.receipt_allocation ra join mfin.receipt r on r.id = ra.receipt_id
    where r.customer_id = p_customer_id and ra.status = 'ACTIVE' and r.status = 'ACTIVE'
      and r.receipt_date between v_from and p_date_to
  ),
  ordered as (
    select *, v_opening + sum(debit - credit) over (order by doc_date, doc_type, doc_number) as running_balance
    from lines
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'date', o.doc_date, 'type', o.doc_type, 'number', o.doc_number,
           'debit', o.debit, 'credit', o.credit, 'balance', o.running_balance
         ) order by o.doc_date, o.doc_type, o.doc_number), '[]'::jsonb),
         coalesce(max(o.running_balance), v_opening)
    into v_lines, v_closing
  from ordered o;

  return jsonb_build_object(
    'customerId', p_customer_id, 'customerName', v_cust_name, 'currency', v_ccy,
    'dateFrom', v_from, 'dateTo', p_date_to,
    'openingBalance', v_opening, 'lines', v_lines, 'closingBalance', v_closing
  );
end;
$function$;

do $$
declare v_md5 text;
begin
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_customer_statement';
  if v_md5 is distinct from 'c9966db340f2ecf2ac443cd7f12640e9' then
    raise exception 'Rollback incomplete: body md5 is %, expected C4''s c9966db340f2ecf2ac443cd7f12640e9.', v_md5;
  end if;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_customer_statement(uuid, date, date)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_customer_statement(uuid, date, date)', 'execute') then
    raise exception 'Rollback changed the execute grants on fn_mfin_customer_statement.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
