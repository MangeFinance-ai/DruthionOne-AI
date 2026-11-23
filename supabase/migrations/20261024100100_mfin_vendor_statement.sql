-- Druthion One / MFin Build Playbook C9 — vendor statement (export) function and screen.
-- The AP mirror of C4 (mfin_p4_01_customer_statement_PROPOSED.sql, live).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c9_01_vendor_statement_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c9_01_vendor_statement_VERIFY.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Money Out has no statement. C4 gave Money In fn_mfin_customer_statement and
-- MFIN_MI_STATEMENT; this file gives Money Out the same thing for one vendor,
-- with the same privilege path (fn_mfin_read_org), the same organization
-- scoping and the same jsonb shape, so one statement component can render both.
--
-- WHERE THE TABLE AND COLUMN NAMES COME FROM
-- mfin.ap_invoice, mfin.payment, mfin.payment_allocation and mfin.vendor are
-- not created anywhere in this repository (they came with the MFIN port);
-- only mfin.ap_credit_note is (20260930233000_mfin_document_lifecycle.sql).
-- Every other column used below is one the repo's own migrations already
-- read or write:
--   ap_invoice      insert list in 20261007210000_uuid_native_mfin.sql
--                   (internal_document_number, invoice_date, total_txn_amount,
--                   transaction_currency_code, status_code, status,
--                   posted_journal_entry_id); void columns from
--                   fn_mfin_void_ap_invoice in 20260930233000 (voided_at,
--                   reversal_journal_entry_id).
--   payment         insert list in 20261007210000 (payment_number,
--                   payment_date, transaction_amount, ...); void columns from
--                   fn_mfin_void_payment in 20260930233000.
--   vendor          insert list in 20260930236000_mfin_go_live.sql
--                   (vendor_name, default_currency_code).
-- plpgsql does not check column names until a function runs, so PART 1
-- checks every one of them in information_schema and refuses on drift.
--
-- ============================================================================
-- HOW THE AP STATEMENT DIFFERS FROM C4, AND WHY
-- ============================================================================
-- Same shape, AP-correct content:
--   - Sides: a bill is a CREDIT (it increases what we owe); a payment and a
--     vendor credit note are DEBITS. balance = running sum(credit - debit),
--     so a positive balance means "owed to the vendor", the way a positive
--     customer balance means "owed by the customer". The debit/credit
--     columns read as the vendor's payable account in our books.
--   - Payments count at their full transaction_amount, not just the
--     allocated part. AP_PAYMENT posts Dr vendor.payable_account_id for the
--     full amount (20260930231000_mfin_gl_posting.sql header), so an
--     unapplied payment really does reduce what we owe. Counting allocations
--     only (as C4 does for receipts) would make an unapplied payment
--     disappear from the statement.
--   - Voids are shown, not hidden. A voided bill, credit note or payment
--     keeps its original line on its own date and gets a VOID_* line that
--     reverses it, dated on its reversal journal's journal_date (falling back
--     to voided_at::date if there is no reversal journal). This matches the
--     GL, which keeps both the original and the reversal. A document that was
--     never posted (posted_journal_entry_id is null) is not on the statement,
--     because it was never in the books.
--   - closingBalance = openingBalance + sum(credit - debit) over the range.
--     ⚠️ C4 (live) computes it as max(running_balance), which is wrong
--     whenever the balance falls during the range: invoice 12,000 then
--     receipt 1,000 gives closingBalance 12,000 instead of 11,000. That is a
--     C4 defect, not copied here. Fixing it needs its own new file because
--     C4 is applied.
--   - The running balance uses an explicit ROWS frame and a unique tiebreak
--     (document id), so two lines with the same date/type/number get
--     different running balances. C4 uses the default RANGE frame, which
--     gives them both the same running balance.
--   - Every document read is also filtered by organization_id = the caller's
--     organization, as well as by vendor (defence in depth; the vendor's
--     own organization is checked too, exactly as C4 does for customers).
--   - admin.fn_session_must_change_password() is checked explicitly. It is
--     not part of fn_mfin_read_org.
--
-- Export: like C4, the function itself is READ-gated. DOWNLOAD is granted
-- so the screen can offer xlsx/CSV export to the same roles C4 offers it to.
-- That gate is in the UI, the same as for C4: anyone with READ can call the
-- function and see the data it returns.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight (drift guards). Refuses unless: the MFIN app and its
--           MFIN_MONEY_OUT module exist; MFIN_MO_STATEMENT and
--           fn_mfin_vendor_statement do not exist yet; C4's
--           MFIN_MI_STATEMENT exists (this mirrors it); the helper functions
--           exist; every table column the function reads exists; display_order 60 is free in
--           Money Out; and the seven role codes and five privilege codes the
--           grants use all exist.
--   PART 2  mfin.fn_mfin_vendor_statement(p_vendor_id, p_date_from, p_date_to)
--           — STABLE, SECURITY DEFINER, fixed search_path, READ on
--           MFIN_MO_STATEMENT via fn_mfin_read_org. Returns
--           {vendorId, vendorName, currency, dateFrom, dateTo, openingBalance,
--            lines[{date, type, number, debit, credit, balance}], closingBalance}.
--           Line types: BILL, CREDIT_NOTE, PAYMENT, VOID_BILL,
--           VOID_CREDIT_NOTE, VOID_PAYMENT.
--   PART 3  Register MFIN_MO_STATEMENT under MFIN_MONEY_OUT, route
--           /mfin/money-out/vendor-statement, component_key
--           mfin.money_out.vendor_statement, display_order 60 (after Expense
--           at 50 in 20260912100000_register_full_mfin_navigation.sql).
--   PART 4  Grants: C4's matrix with AR_ADMIN replaced by AP_ADMIN (the same
--           Money Out row C5 used): MFIN_ADMIN, FINAD = FULL_ACCESS;
--           AP_ADMIN = READ+DOWNLOAD; OWNER, ACCOUNTANT =
--           READ+CREATE+UPDATE+DOWNLOAD (file 03's Money Out row);
--           CONTROLLER, AUDITOR = READ+DOWNLOAD.
--   PART 5  Closing assertions (postcheck).
--
-- Not in this file: a frontend. The component registry
-- (src/features/mfin/mfin-component-registry.ts) has no
-- 'mfin.money_out.vendor_statement' key, and none for C4's
-- 'mfin.money_in.customer_statement' either, so the menu entry resolves to
-- null and fails closed until a screen is registered there.
--
-- Schema: mfin, admin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
  v_missing text;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  if v_application_id is null then raise exception 'C9 preflight: the MFIN application row is missing or inactive. Nothing was changed.'; end if;

  select module_id into v_module_id from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_MONEY_OUT' and status = true;
  if v_module_id is null then raise exception 'C9 preflight: MFIN has no active MFIN_MONEY_OUT module. Nothing was changed.'; end if;

  if exists (select 1 from admin.application_interface where application_id = v_application_id and interface_code = 'MFIN_MO_STATEMENT') then
    raise exception 'C9 preflight: MFIN_MO_STATEMENT already exists. Nothing was changed.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_vendor_statement') then
    raise exception 'C9 preflight: mfin.fn_mfin_vendor_statement already exists. Nothing was changed.';
  end if;

  -- C9 mirrors C4; refuse if C4 is not live.
  if not exists (select 1 from admin.application_interface where application_id = v_application_id and interface_code = 'MFIN_MI_STATEMENT' and status = true) then
    raise exception 'C9 preflight: MFIN_MI_STATEMENT (C4) is not registered. This file mirrors it. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_customer_statement') then
    raise exception 'C9 preflight: mfin.fn_mfin_customer_statement (C4) not found. This file mirrors it. Nothing was changed.';
  end if;

  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_read_org') then
    raise exception 'C9 preflight: mfin.fn_mfin_read_org not found. It is the privilege check. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'admin' and p.proname = 'fn_session_must_change_password') then
    raise exception 'C9 preflight: admin.fn_session_must_change_password not found. Nothing was changed.';
  end if;

  -- Every column PART 2 reads. plpgsql would only discover a wrong name at call time.
  select string_agg(e.t || '.' || e.c, ', ' order by e.t, e.c) into v_missing
  from (values
    ('ap_invoice', 'id'), ('ap_invoice', 'organization_id'), ('ap_invoice', 'vendor_id'), ('ap_invoice', 'invoice_date'),
    ('ap_invoice', 'internal_document_number'), ('ap_invoice', 'total_txn_amount'), ('ap_invoice', 'transaction_currency_code'),
    ('ap_invoice', 'status'), ('ap_invoice', 'status_code'), ('ap_invoice', 'posted_journal_entry_id'),
    ('ap_invoice', 'reversal_journal_entry_id'), ('ap_invoice', 'voided_at'),
    ('ap_credit_note', 'id'), ('ap_credit_note', 'organization_id'), ('ap_credit_note', 'vendor_id'), ('ap_credit_note', 'credit_date'),
    ('ap_credit_note', 'credit_note_number'), ('ap_credit_note', 'total_txn_amount'), ('ap_credit_note', 'status'),
    ('ap_credit_note', 'status_code'), ('ap_credit_note', 'posted_journal_entry_id'),
    ('ap_credit_note', 'reversal_journal_entry_id'), ('ap_credit_note', 'voided_at'),
    ('payment', 'id'), ('payment', 'organization_id'), ('payment', 'vendor_id'), ('payment', 'payment_date'),
    ('payment', 'payment_number'), ('payment', 'transaction_amount'), ('payment', 'status'), ('payment', 'status_code'),
    ('payment', 'posted_journal_entry_id'), ('payment', 'reversal_journal_entry_id'), ('payment', 'voided_at'),
    ('vendor', 'id'), ('vendor', 'organization_id'), ('vendor', 'vendor_name'), ('vendor', 'default_currency_code'),
    ('journal_entry', 'id'), ('journal_entry', 'journal_date')
  ) as e(t, c)
  where not exists (select 1 from information_schema.columns ic
                    where ic.table_schema = 'mfin' and ic.table_name = e.t and ic.column_name = e.c);
  if v_missing is not null then
    raise exception 'C9 preflight (schema drift): column(s) the vendor statement reads are missing: %. Nothing was changed.', v_missing;
  end if;

  if exists (select 1 from admin.application_interface where module_id = v_module_id and display_order = 60 and status = true) then
    raise exception 'C9 preflight: display_order 60 is already taken in MFIN_MONEY_OUT. Pick another before applying. Nothing was changed.';
  end if;

  select string_agg(x.code, ', ' order by x.code) into v_missing
  from unnest(array['MFIN_ADMIN', 'FINAD', 'AP_ADMIN', 'OWNER', 'ACCOUNTANT', 'CONTROLLER', 'AUDITOR']) as x(code)
  where not exists (select 1 from admin.role r where r.role_code = x.code);
  if v_missing is not null then
    raise exception 'C9 preflight: role code(s) not found: %. The grants would be silently incomplete. Nothing was changed.', v_missing;
  end if;

  select string_agg(x.code, ', ' order by x.code) into v_missing
  from unnest(array['FULL_ACCESS', 'READ', 'CREATE', 'UPDATE', 'DOWNLOAD']) as x(code)
  where not exists (select 1 from admin.privilege p where p.privilege_code = x.code);
  if v_missing is not null then
    raise exception 'C9 preflight: privilege code(s) not found: %. Nothing was changed.', v_missing;
  end if;
end $$;

-- ============================================================================
-- PART 2 — The function.
-- ============================================================================
create or replace function mfin.fn_mfin_vendor_statement(
  p_vendor_id uuid,
  p_date_from date default null,
  p_date_to   date default current_date
)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_vend_org bigint;
  v_vend_name text;
  v_vend_ccy text;
  v_ccy text;
  v_from date;
  v_to date;
  v_opening numeric;
  v_lines jsonb;
  v_closing numeric;
begin
  -- Authenticated, active app user, active organization, READ on MFIN_MO_STATEMENT.
  v_org := mfin.fn_mfin_read_org('MFIN_MO_STATEMENT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  select v.organization_id, v.vendor_name, v.default_currency_code into v_vend_org, v_vend_name, v_vend_ccy
  from mfin.vendor v where v.id = p_vendor_id;
  if v_vend_org is null then
    raise exception 'Unknown vendor.' using errcode = 'foreign_key_violation';
  end if;
  if v_vend_org <> v_org then
    raise exception 'That vendor does not belong to the current organization.' using errcode = '42501';
  end if;

  v_from := coalesce(p_date_from, '1900-01-01'::date);
  v_to := coalesce(p_date_to, current_date);
  if v_from > v_to then
    raise exception 'The statement start date % is after its end date %.', v_from, v_to using errcode = 'invalid_parameter_value';
  end if;

  select i.transaction_currency_code into v_ccy
  from mfin.ap_invoice i where i.vendor_id = p_vendor_id and i.organization_id = v_org
  order by i.invoice_date desc limit 1;
  v_ccy := coalesce(v_ccy, v_vend_ccy);

  -- Every posted movement on this vendor's payable up to v_to. AP sides: a bill is
  -- a credit, a credit note or payment is a debit, and each VOID_* line reverses
  -- its original on the reversal journal's date.
  with events as (
    select i.invoice_date as doc_date, 1 as sort_key, 'BILL'::text as doc_type, i.internal_document_number as doc_number,
           0::numeric as debit, i.total_txn_amount as credit, i.id as doc_id
    from mfin.ap_invoice i
    where i.vendor_id = p_vendor_id and i.organization_id = v_org and i.status = 'ACTIVE'
      and i.status_code in ('POSTED', 'VOID') and i.posted_journal_entry_id is not null
    union all
    select cn.credit_date, 2, 'CREDIT_NOTE', cn.credit_note_number, cn.total_txn_amount, 0, cn.id
    from mfin.ap_credit_note cn
    where cn.vendor_id = p_vendor_id and cn.organization_id = v_org and cn.status = 'ACTIVE'
      and cn.status_code in ('POSTED', 'VOID') and cn.posted_journal_entry_id is not null
    union all
    select p.payment_date, 3, 'PAYMENT', p.payment_number, p.transaction_amount, 0, p.id
    from mfin.payment p
    where p.vendor_id = p_vendor_id and p.organization_id = v_org and p.status = 'ACTIVE'
      and p.status_code in ('POSTED', 'VOID') and p.posted_journal_entry_id is not null
    union all
    select coalesce(rj.journal_date, i.voided_at::date), 4, 'VOID_BILL', i.internal_document_number, i.total_txn_amount, 0, i.id
    from mfin.ap_invoice i left join mfin.journal_entry rj on rj.id = i.reversal_journal_entry_id
    where i.vendor_id = p_vendor_id and i.organization_id = v_org and i.status = 'ACTIVE'
      and i.status_code = 'VOID' and i.posted_journal_entry_id is not null
    union all
    select coalesce(rj.journal_date, cn.voided_at::date), 5, 'VOID_CREDIT_NOTE', cn.credit_note_number, 0, cn.total_txn_amount, cn.id
    from mfin.ap_credit_note cn left join mfin.journal_entry rj on rj.id = cn.reversal_journal_entry_id
    where cn.vendor_id = p_vendor_id and cn.organization_id = v_org and cn.status = 'ACTIVE'
      and cn.status_code = 'VOID' and cn.posted_journal_entry_id is not null
    union all
    select coalesce(rj.journal_date, p.voided_at::date), 6, 'VOID_PAYMENT', p.payment_number, 0, p.transaction_amount, p.id
    from mfin.payment p left join mfin.journal_entry rj on rj.id = p.reversal_journal_entry_id
    where p.vendor_id = p_vendor_id and p.organization_id = v_org and p.status = 'ACTIVE'
      and p.status_code = 'VOID' and p.posted_journal_entry_id is not null
  ),
  opening as (
    select coalesce(sum(e.credit - e.debit), 0) as amount from events e where e.doc_date < v_from
  ),
  ordered as (
    select e.*,
           o.amount + sum(e.credit - e.debit) over (
             order by e.doc_date, e.sort_key, e.doc_number, e.doc_id
             rows between unbounded preceding and current row) as running_balance
    from events e cross join opening o
    where e.doc_date between v_from and v_to
  )
  select o.amount,
         coalesce((select jsonb_agg(jsonb_build_object(
                     'date', x.doc_date, 'type', x.doc_type, 'number', x.doc_number,
                     'debit', x.debit, 'credit', x.credit, 'balance', x.running_balance
                   ) order by x.doc_date, x.sort_key, x.doc_number, x.doc_id) from ordered x), '[]'::jsonb),
         o.amount + coalesce((select sum(x.credit - x.debit) from ordered x), 0)
    into v_opening, v_lines, v_closing
  from opening o;

  return jsonb_build_object(
    'vendorId', p_vendor_id, 'vendorName', v_vend_name, 'currency', v_ccy,
    'dateFrom', v_from, 'dateTo', v_to,
    'openingBalance', v_opening, 'lines', v_lines, 'closingBalance', v_closing
  );
end;
$function$;

comment on function mfin.fn_mfin_vendor_statement is
  'Vendor statement: opening balance as of dateFrom, then every posted bill, vendor credit note and payment in range, plus a VOID_* line reversing each voided one on its reversal date, with a running balance (positive = owed to the vendor) and a closing balance. Read-only. Backs the Vendor Statement screen (xlsx/CSV export via DOWNLOAD).';

revoke all on function mfin.fn_mfin_vendor_statement(uuid, date, date) from public, anon;
grant execute on function mfin.fn_mfin_vendor_statement(uuid, date, date) to authenticated;

-- ============================================================================
-- PART 3 — Register the screen.
-- ============================================================================
do $$
declare v_application_id bigint; v_module_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  select module_id into v_module_id from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_MONEY_OUT' and status = true;
  if v_module_id is null then raise exception 'MFIN has no active MFIN_MONEY_OUT module. Nothing was changed.'; end if;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name,
     interface_description, interface_type, route, component_key, is_navigable, display_order, status)
  values
    (v_application_id, v_module_id, null, 'MFIN_MO_STATEMENT', 'Vendor Statement',
     'A running-balance statement of bills, vendor credits, payments and voids for one vendor, exportable to Excel or CSV.',
     'PAGE', '/mfin/money-out/vendor-statement', 'mfin.money_out.vendor_statement', true, 60, true);
end $$;

-- ============================================================================
-- PART 4 — Grants. C4's matrix, with AR_ADMIN replaced by AP_ADMIN.
-- ============================================================================
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'MFIN_MO_STATEMENT'
join admin.privilege p on (
     (r.role_code in ('MFIN_ADMIN', 'FINAD') and p.privilege_code = 'FULL_ACCESS')
  or (r.role_code = 'AP_ADMIN' and p.privilege_code in ('READ', 'DOWNLOAD'))
  or (r.role_code in ('OWNER', 'ACCOUNTANT') and p.privilege_code in ('READ', 'CREATE', 'UPDATE', 'DOWNLOAD'))
  or (r.role_code in ('CONTROLLER', 'AUDITOR') and p.privilege_code in ('READ', 'DOWNLOAD'))
)
where r.role_code in ('MFIN_ADMIN', 'FINAD', 'AP_ADMIN', 'OWNER', 'ACCOUNTANT', 'CONTROLLER', 'AUDITOR');

-- ============================================================================
-- PART 5 — Closing assertions.
-- ============================================================================
do $$
declare v_count int; v_grant_count int; v_bad text;
begin
  select count(*) into v_count from admin.application_interface
  where interface_code = 'MFIN_MO_STATEMENT' and status = true
    and component_key = 'mfin.money_out.vendor_statement'
    and route = '/mfin/money-out/vendor-statement';
  if v_count <> 1 then
    raise exception 'Expected exactly one active MFIN_MO_STATEMENT interface, found %.', v_count;
  end if;

  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'mfin' and p.proname = 'fn_mfin_vendor_statement'
      and p.prosecdef and p.provolatile = 's'
      and p.proconfig @> array['search_path=mfin, admin, pg_temp']
  ) then
    raise exception 'fn_mfin_vendor_statement is not STABLE SECURITY DEFINER with search_path mfin, admin, pg_temp.';
  end if;
  if has_function_privilege('anon', 'mfin.fn_mfin_vendor_statement(uuid, date, date)', 'execute') then
    raise exception 'anon can execute fn_mfin_vendor_statement.';
  end if;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_vendor_statement(uuid, date, date)', 'execute') then
    raise exception 'authenticated cannot execute fn_mfin_vendor_statement.';
  end if;

  -- Every role code holds exactly its intended privilege set, and no other role holds anything.
  with expected(role_code, privs) as (values
    ('MFIN_ADMIN', array['FULL_ACCESS']), ('FINAD', array['FULL_ACCESS']),
    ('AP_ADMIN', array['DOWNLOAD', 'READ']),
    ('OWNER', array['CREATE', 'DOWNLOAD', 'READ', 'UPDATE']), ('ACCOUNTANT', array['CREATE', 'DOWNLOAD', 'READ', 'UPDATE']),
    ('CONTROLLER', array['DOWNLOAD', 'READ']), ('AUDITOR', array['DOWNLOAD', 'READ'])
  ),
  actual as (
    select r.role_code, array_agg(distinct p.privilege_code::text order by p.privilege_code::text) as privs
    from admin.role_interface_privilege rip
    join admin.application_interface ai on ai.interface_id = rip.interface_id
    join admin.role r on r.role_id = rip.role_id
    join admin.privilege p on p.privilege_id = rip.privilege_id
    where ai.interface_code = 'MFIN_MO_STATEMENT'
    group by r.role_code
  )
  select string_agg(coalesce(e.role_code, a.role_code::text) || ' expected ' || coalesce(e.privs::text, '{}') || ' got ' || coalesce(a.privs::text, '{}'), '; ')
    into v_bad
  from expected e full join actual a on a.role_code::text = e.role_code
  where e.privs is distinct from a.privs;
  if v_bad is not null then
    raise exception 'MFIN_MO_STATEMENT grants differ from the intended matrix: %.', v_bad;
  end if;

  select count(*) into v_grant_count from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id
  where ai.interface_code = 'MFIN_MO_STATEMENT';
  raise notice 'MFIN_MO_STATEMENT registered with % grant row(s). fn_mfin_vendor_statement created and executable by authenticated only.', v_grant_count;
end $$;

notify pgrst, 'reload schema';

commit;
