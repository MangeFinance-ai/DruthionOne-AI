-- Druthion One / MFin Build Playbook C9b — fix fn_mfin_customer_statement's closingBalance (C4).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c9b_01_fix_customer_statement_closing_PROPOSED_rollback.sql
--
-- ============================================================================
-- THE DEFECT
-- ============================================================================
-- C4 (mfin_p4_01_customer_statement_PROPOSED.sql, live) computes
--   closingBalance = coalesce(max(o.running_balance), v_opening)
-- i.e. the HIGHEST running balance in the range, not the last one. Any range
-- in which the balance falls reports the peak instead of the end: a 12,000
-- invoice followed by a 1,000 receipt reports closingBalance 12,000, while
-- the lines themselves end at 11,000. Found while writing C9 (the vendor
-- statement, which does not copy it).
--
-- ============================================================================
-- THE FIX, AND ONLY THE FIX
-- ============================================================================
-- closingBalance becomes the running balance on the last line (the lines
-- array is already built in date order: doc_date, doc_type, doc_number), or
-- the opening balance when the range has no lines:
--   v_closing := coalesce((v_lines -> -1 ->> 'balance')::numeric, v_opening);
-- Nothing else changes: same signature and defaults, STABLE, SECURITY
-- DEFINER, search_path, privilege check, line selection, ordering, running
-- balance (still the default RANGE frame, so tied lines still share a
-- balance; the last one carries the full total, so the closing figure is
-- right either way), keys and types of the result. CREATE OR REPLACE keeps
-- the function's comment and its execute grants.
--
-- The body below is C4's body with exactly one fragment replaced. This file
-- pins both versions by md5(prosrc):
--   C4 body (expected live before this file):  c9966db340f2ecf2ac443cd7f12640e9
--   C9b body (expected live after this file):  cd6ee27d18e1a4958924d0d9d2443026
-- The preflight refuses unless the live body is byte-for-byte C4's, which is
-- also what makes the rollback an exact restore.
--
-- ============================================================================
-- HOW THE CLOSING ASSERTION PROVES 12,000 THEN 1,000 GIVES 11,000
-- ============================================================================
-- The function cannot be called from the SQL Editor: fn_mfin_read_org
-- requires auth.uid(). So nothing in this file's own checks calls it, or
-- anything else that reads auth.uid(). PART 3 instead:
--   (a) checks that the live body's md5 is the C9b md5 above, so the deployed
--       text is exactly this file's;
--   (b) runs the function's own line-building statement, copied unchanged
--       (the same ordered CTE, window and jsonb_agg), over a VALUES list of
--       one 12,000 invoice then one 1,000 receipt, and applies the new closing
--       expression: it must give 11,000. It also checks that the old expression
--       gives 12,000 on the same data, so the test really does reproduce the
--       defect, and that a range with no lines gives the opening balance;
--   (c) checks that the deployed body contains that exact closing expression
--       and no longer contains max(o.running_balance).
-- No table is read or written by the proof.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_count int; v_md5 text;
begin
  select count(*) into v_count from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_customer_statement';
  if v_count <> 1 then
    raise exception 'C9b preflight: expected exactly one mfin.fn_mfin_customer_statement, found %. Nothing was changed.', v_count;
  end if;

  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_customer_statement';
  if v_md5 = 'cd6ee27d18e1a4958924d0d9d2443026' then
    raise exception 'C9b preflight: fn_mfin_customer_statement already has the C9b body. Nothing was changed.';
  end if;
  if v_md5 <> 'c9966db340f2ecf2ac443cd7f12640e9' then
    raise exception 'C9b preflight (drift): the live fn_mfin_customer_statement body (md5 %) is not C4''s (c9966db340f2ecf2ac443cd7f12640e9). Compare pg_get_functiondef with mfin_p4_01 before applying. Nothing was changed.', v_md5;
  end if;

  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'mfin' and p.proname = 'fn_mfin_customer_statement'
      and p.prosecdef and p.provolatile = 's'
      and p.proconfig = array['search_path=mfin, admin, pg_temp']
      and pg_get_function_arguments(p.oid) = 'p_customer_id uuid, p_date_from date DEFAULT NULL::date, p_date_to date DEFAULT CURRENT_DATE'
      and p.prorettype = 'jsonb'::regtype
  ) then
    raise exception 'C9b preflight (drift): fn_mfin_customer_statement''s signature or attributes are not C4''s. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The function: C4's body, closing balance fixed.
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
         ) order by o.doc_date, o.doc_type, o.doc_number), '[]'::jsonb)
    into v_lines
  from ordered o;

  -- C9b: the closing balance is the running balance on the last line (v_lines is
  -- already in date order), or the opening balance when the range has no lines.
  -- C4 took the highest running balance instead, which overstated the closing
  -- balance whenever it fell during the range.
  v_closing := coalesce((v_lines -> -1 ->> 'balance')::numeric, v_opening);

  return jsonb_build_object(
    'customerId', p_customer_id, 'customerName', v_cust_name, 'currency', v_ccy,
    'dateFrom', v_from, 'dateTo', p_date_to,
    'openingBalance', v_opening, 'lines', v_lines, 'closingBalance', v_closing
  );
end;
$function$;

-- ============================================================================
-- PART 3 — Closing assertions.
-- ============================================================================
do $$
declare
  v_src text;
  v_opening numeric;
  v_lines jsonb;
  v_old numeric;
  v_new numeric;
begin
  -- (a) the deployed body is exactly this file's, and nothing about the function's shape moved.
  select p.prosrc into v_src from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_customer_statement'
    and p.prosecdef and p.provolatile = 's'
    and p.proconfig = array['search_path=mfin, admin, pg_temp']
    and pg_get_function_arguments(p.oid) = 'p_customer_id uuid, p_date_from date DEFAULT NULL::date, p_date_to date DEFAULT CURRENT_DATE'
    and p.prorettype = 'jsonb'::regtype;
  if v_src is null then
    raise exception 'fn_mfin_customer_statement''s signature or attributes changed.';
  end if;
  if md5(v_src) <> 'cd6ee27d18e1a4958924d0d9d2443026' then
    raise exception 'fn_mfin_customer_statement body md5 is %, expected cd6ee27d18e1a4958924d0d9d2443026.', md5(v_src);
  end if;
  if has_function_privilege('anon', 'mfin.fn_mfin_customer_statement(uuid, date, date)', 'execute') then
    raise exception 'anon can execute fn_mfin_customer_statement.';
  end if;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_customer_statement(uuid, date, date)', 'execute') then
    raise exception 'authenticated lost execute on fn_mfin_customer_statement.';
  end if;

  -- (c) the deployed closing expression is the one tested below.
  if position('v_closing := coalesce((v_lines -> -1 ->> ''balance'')::numeric, v_opening);' in v_src) = 0 then
    raise exception 'The new closing-balance expression is not in the deployed body.';
  end if;
  if position('max(o.running_balance)' in v_src) > 0 then
    raise exception 'The deployed body still contains max(o.running_balance).';
  end if;

  -- (b) 12,000 invoice then 1,000 receipt, opening 0. The statement is the function's own,
  -- with the lines CTE replaced by VALUES.
  v_opening := 0;
  with lines(doc_date, doc_type, doc_number, debit, credit) as (values
    ('2026-01-01'::date, 'INVOICE'::text, 'INV-TEST-1'::text, 12000::numeric, 0::numeric),
    ('2026-01-05'::date, 'RECEIPT'::text, 'RCT-TEST-1'::text, 0::numeric, 1000::numeric)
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
    into v_lines, v_old
  from ordered o;
  v_new := coalesce((v_lines -> -1 ->> 'balance')::numeric, v_opening);
  if v_old <> 12000 then
    raise exception 'Test data did not reproduce the defect: the old expression gave %, expected 12000.', v_old;
  end if;
  if v_new <> 11000 then
    raise exception 'Fixed closing balance for 12,000 invoice then 1,000 receipt is %, expected 11000.', v_new;
  end if;
  if (v_lines -> -1 ->> 'balance')::numeric <> 11000 or jsonb_array_length(v_lines) <> 2 then
    raise exception 'Test lines are not what the statement would return: %.', v_lines;
  end if;

  -- No lines in range: closing = opening.
  v_new := coalesce(('[]'::jsonb -> -1 ->> 'balance')::numeric, 500::numeric);
  if v_new is distinct from 500::numeric then
    raise exception 'With no lines the closing balance is %, expected the opening balance 500.', v_new;
  end if;

  raise notice 'fn_mfin_customer_statement fixed: 12,000 invoice then 1,000 receipt closes at % (C4 gave %). Body md5 cd6ee27d18e1a4958924d0d9d2443026.', 11000, v_old;
end $$;

notify pgrst, 'reload schema';

commit;
