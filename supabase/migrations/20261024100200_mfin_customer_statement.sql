-- Druthion One / MFin Build Playbook P4 — customer statement (export) function and screen.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p4_01_customer_statement_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- P4's prompt (file 02) asks for "customer statement export (xlsx/CSV via
-- DOWNLOAD)". Confirmed read-only against production: no customer-statement
-- function exists anywhere in mfin, and fn_mfin_run_report's report keys are
-- a hardcoded CASE, not data-driven, so this is genuinely new read-only
-- logic — unlike P3, this one function in P4 is not just reuse.
--
-- The statement is built from exactly the same fields the GL already trusts
-- for AR ageing: mfin.ar_invoice (debit = total_txn_amount), mfin.ar_credit_note
-- (credit = total_txn_amount), mfin.receipt_allocation joined to mfin.receipt
-- (credit = allocated_txn_amount) — only POSTED documents, running balance by
-- date. Validated read-only against a real customer in production before
-- writing this function: one $12,000 invoice (INV-2026-000001) with a $1,000
-- receipt allocation produces a running balance of $11,000, which matches
-- that invoice's own outstanding_txn_amount exactly. The function itself adds
-- no new write path — it is STABLE and reads only.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if MFIN_MI_STATEMENT or fn_mfin_customer_statement
--           already exist.
--   PART 2  mfin.fn_mfin_customer_statement(p_customer_id, p_date_from, p_date_to)
--           — privilege-checked read via fn_mfin_read_org on MFIN_MI_STATEMENT,
--           returns {customer, currency, openingBalance, lines[], closingBalance}
--           in the same {columns/rows}-free, UI-friendly jsonb shape the other
--           report functions use, scoped to the caller's own organization via
--           the customer's organization_id (defensive check even though RLS
--           on the underlying tables already enforces this).
--   PART 3  Register MFIN_MI_STATEMENT under MFIN_MONEY_IN, route
--           /mfin/money-in/customer-statement, display_order 60 (after
--           Collections at 50 — confirmed live).
--   PART 4  Grants: READ + DOWNLOAD for every role that already holds DOWNLOAD
--           on the other Money In screens (MFIN_ADMIN, FINAD = FULL_ACCESS;
--           AR_ADMIN = READ+DOWNLOAD matching its existing Money In pattern;
--           OWNER/ACCOUNTANT = READ+CREATE+UPDATE+DOWNLOAD per file 03's
--           matrix treating this as part of the Money In group; CONTROLLER/
--           AUDITOR = READ+DOWNLOAD). No CREATE/UPDATE privilege does
--           anything here — the function has no write path — but is included
--           so the matrix in file 03 stays internally consistent with how it
--           described the Money In group as a whole.
--   PART 5  Closing assertions.
--
-- Schema: mfin, admin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_application_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  if v_application_id is null then raise exception 'The MFIN application row is missing or inactive. Nothing was changed.'; end if;

  if exists (select 1 from admin.application_interface where application_id = v_application_id and interface_code = 'MFIN_MI_STATEMENT') then
    raise exception 'MFIN_MI_STATEMENT already exists. Nothing was changed.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_customer_statement') then
    raise exception 'mfin.fn_mfin_customer_statement already exists. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_read_org') then
    raise exception 'mfin.fn_mfin_read_org not found — this file assumes it exists for the privilege check. Re-verify before applying.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The function.
-- ============================================================================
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

comment on function mfin.fn_mfin_customer_statement is
  'Customer statement: opening balance as of dateFrom, posted invoices/credit notes/receipt allocations in range with a running balance, closing balance. Read-only. Backs the Customer Statement screen (xlsx/CSV export via DOWNLOAD).';

revoke all on function mfin.fn_mfin_customer_statement(uuid, date, date) from public, anon;
grant execute on function mfin.fn_mfin_customer_statement(uuid, date, date) to authenticated;

-- ============================================================================
-- PART 3 — Register the screen.
-- ============================================================================
do $$
declare v_application_id bigint; v_module_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  select module_id into v_module_id from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_MONEY_IN' and status = true;
  if v_module_id is null then raise exception 'MFIN has no active MFIN_MONEY_IN module. Nothing was changed.'; end if;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name,
     interface_description, interface_type, route, component_key, is_navigable, display_order, status)
  values
    (v_application_id, v_module_id, null, 'MFIN_MI_STATEMENT', 'Customer Statement',
     'A running-balance statement of invoices, credit notes and receipts for one customer, exportable to Excel or CSV.',
     'PAGE', '/mfin/money-in/customer-statement', 'mfin.money_in.customer_statement', true, 60, true);
end $$;

-- ============================================================================
-- PART 4 — Grants.
-- ============================================================================
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'MFIN_MI_STATEMENT'
join admin.privilege p on (
     (r.role_code in ('MFIN_ADMIN', 'FINAD') and p.privilege_code = 'FULL_ACCESS')
  or (r.role_code = 'AR_ADMIN' and p.privilege_code in ('READ', 'DOWNLOAD'))
  or (r.role_code in ('OWNER', 'ACCOUNTANT') and p.privilege_code in ('READ', 'CREATE', 'UPDATE', 'DOWNLOAD'))
  or (r.role_code in ('CONTROLLER', 'AUDITOR') and p.privilege_code in ('READ', 'DOWNLOAD'))
)
where r.role_code in ('MFIN_ADMIN', 'FINAD', 'AR_ADMIN', 'OWNER', 'ACCOUNTANT', 'CONTROLLER', 'AUDITOR');

-- ============================================================================
-- PART 5 — Closing assertions.
-- ============================================================================
do $$
declare v_count int; v_grant_count int;
begin
  select count(*) into v_count from admin.application_interface
  where interface_code = 'MFIN_MI_STATEMENT' and status = true
    and component_key = 'mfin.money_in.customer_statement'
    and route = '/mfin/money-in/customer-statement';
  if v_count <> 1 then
    raise exception 'Expected exactly one active MFIN_MI_STATEMENT interface, found %.', v_count;
  end if;

  select count(*) into v_grant_count from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id
  where ai.interface_code = 'MFIN_MI_STATEMENT';
  raise notice 'MFIN_MI_STATEMENT registered with % grant row(s). fn_mfin_customer_statement created and executable by authenticated.', v_grant_count;
end $$;

notify pgrst, 'reload schema';

commit;
