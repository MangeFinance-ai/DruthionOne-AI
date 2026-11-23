-- Druthion One / MFin P11c — AR / AP ageing: posted documents only, and unapplied receipts / payments as credits.
-- ⚠️ PROPOSED. NOT APPLIED TO PRODUCTION BY THIS SESSION. Uday applies it in the Supabase SQL Editor, once.
-- Rollback:  supabase/ats-adoption/rollbacks/mfin_p11c_ageing_posted_and_unapplied_PROPOSED_rollback.sql
-- Verify:    supabase/ats-adoption/mfin_p11c_ageing_posted_and_unapplied_VERIFY.sql (read-only)
-- Test:      supabase/ats-adoption/mfin_p11_ledger_reports_TEST.sql (rolled back; applies this body inside its own
--            transaction when it is not live yet, so it can be run BEFORE this file as well as after)
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
--
-- ============================================================================
-- ONE LIVE FUNCTION, ITS AGEING BRANCH ONLY
-- ============================================================================
--   mfin.fn_mfin_run_report(text,jsonb)  before 8701a512b87cda0a27ff06916c97ddf5  (CRLF; C16-2's)
--                                        after  3c8be2e0ee1696e8e5e3fa81d942e4ae
--   Rebuilt from its live definition (pg_get_functiondef) by text substitution, as C13b / C14b-7a / C16-2 did; every
--   substitution's occurrence count is pinned, and the md5 is checked before and after. The "before" body was
--   reproduced byte for byte from the repository (20260930232000 + C14b-7a + C16-2, CRLF) and hashes to the pin above,
--   so the "after" pin is exact. mfin.fn_mfin_report_export calls fn_mfin_run_report, so exports follow.
--   Nothing outside the 'ar-aging' / 'ap-aging' branch changes: TB, BS, IS and project margin are byte-identical.
--
-- ============================================================================
-- THE DEFECTS (P11, verified live 2026-10-27)
-- ============================================================================
--   D1  The documents CTE had no status_code check: an UNPOSTED (DRAFT) invoice with an outstanding amount appeared in
--       AR ageing while the ledger did not have it (P11 TEST: a 777 DRAFT moved the customer's ageing, not the TB).
--   D2  Ageing read only invoices / bills: an unapplied receipt lowers the AR control account (Dr bank, Cr AR at posting)
--       but never the ageing, so ageing ≠ GL by the unapplied cash (P11 TEST: a 500 receipt moved AR GL -500, ageing 0;
--       org 221 differs by its 35,920 unapplied receipt). Same for unapplied vendor payments and AP.
--
-- ============================================================================
-- THE FIX
-- ============================================================================
--   1. Both document queries: `and i.status_code = 'POSTED'`.
--   2. A money column "Unapplied" between 90+ and Total. Per party, every ACTIVE, POSTED receipt (AR) / payment (AP) of
--      this book dated on or before the as-of date with money not yet allocated: −(transaction_amount − Σ ACTIVE
--      allocations) × coalesce(exchange_rate, 1) — a NEGATIVE amount (a credit). A party with only unapplied cash still
--      gets a row. Total = buckets + Unapplied, so the report total equals the control account balance; the Total row
--      carries the new column.
--   3. The caption gains " · unapplied receipts/payments shown as credits" only when any row has an unapplied amount.
--   Allocations are counted as they stand now, like the invoices' outstanding amounts (the ageing is not an as-of
--   reconstruction of settlements; unchanged).
--
-- RULES: one transaction; lock_timeout; named preflight errors; SECURITY DEFINER, search_path, owner and grants are
-- kept (CREATE OR REPLACE of the function's own definition); no grant, role or data changes; postcheck; NOTIFY pgrst.

begin;
set local lock_timeout = '5s';

create or replace function pg_temp.p11c_rewrite(p_fn regprocedure, p_md5 text, p_subs jsonb, p_label text)
returns text
language plpgsql
as $$
declare v_def text; v_src text; s jsonb; v_n int;
begin
  select prosrc into v_src from pg_proc where oid = p_fn;
  if md5(v_src) <> p_md5 then
    raise exception '% (drift): % body md5 is %, expected %. Nothing was changed.', p_label, p_fn, md5(v_src), p_md5;
  end if;
  v_def := pg_get_functiondef(p_fn);
  for s in select * from jsonb_array_elements(p_subs) loop
    v_n := (length(v_def) - length(replace(v_def, s->>'old', ''))) / length(s->>'old');
    if v_n <> (s->>'count')::int then
      raise exception '% (drift): in %, "%" occurs % time(s), expected %. Nothing was changed.', p_label, p_fn, s->>'old', v_n, s->>'count';
    end if;
    v_def := replace(v_def, s->>'old', s->>'new');
  end loop;
  execute v_def;
  select md5(prosrc) into v_src from pg_proc where oid = p_fn;
  return v_src;
end $$;

-- ============================================================================
-- PART 1 — Preflight: the columns the new branch reads.
-- ============================================================================
do $$
declare v_missing text;
begin
  if to_regprocedure('mfin.fn_mfin_run_report(text,jsonb)') is null then
    raise exception 'P11c preflight: mfin.fn_mfin_run_report(text,jsonb) does not exist. Nothing was changed.';
  end if;
  select string_agg(t || '.' || c, ', ') into v_missing from (values
    ('ar_invoice', 'status_code'), ('ap_invoice', 'status_code'),
    ('receipt', 'customer_id'), ('receipt', 'transaction_amount'), ('receipt', 'exchange_rate'), ('receipt', 'receipt_date'),
    ('receipt', 'status'), ('receipt', 'status_code'), ('receipt', 'accounting_book_id'), ('receipt', 'organization_id'),
    ('payment', 'vendor_id'), ('payment', 'transaction_amount'), ('payment', 'exchange_rate'), ('payment', 'payment_date'),
    ('payment', 'status'), ('payment', 'status_code'), ('payment', 'accounting_book_id'), ('payment', 'organization_id'),
    ('receipt_allocation', 'receipt_id'), ('receipt_allocation', 'allocated_txn_amount'), ('receipt_allocation', 'status'),
    ('payment_allocation', 'payment_id'), ('payment_allocation', 'allocated_txn_amount'), ('payment_allocation', 'status')) x(t, c)
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = x.t and ic.column_name = x.c);
  if v_missing is not null then
    raise exception 'P11c preflight (drift): column(s) missing: %. Nothing was changed.', v_missing;
  end if;
end $$;

-- ============================================================================
-- PART 2 — The rewrite (md5-pinned before and after; every substitution count pinned).
-- ============================================================================
do $$
declare v text;
begin
  v := pg_temp.p11c_rewrite('mfin.fn_mfin_run_report(text,jsonb)'::regprocedure, '8701a512b87cda0a27ff06916c97ddf5', jsonb_build_array(
    jsonb_build_object('old', $s$jsonb_build_object('key', 'd90p', 'label', '90+ days', 'align', 'right', 'money', true),$s$,
                       'new', regexp_replace($s$jsonb_build_object('key', 'd90p', 'label', '90+ days', 'align', 'right', 'money', true),
      jsonb_build_object('key', 'unapplied', 'label', 'Unapplied', 'align', 'right', 'money', true),$s$, E'\r?\n', E'\r\n', 'g'), 'count', 1),
    jsonb_build_object('old', $s$and i.outstanding_txn_amount > 0 and i.posting_date <= v_as_of$s$,
                       'new', $s$and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0 and i.posting_date <= v_as_of$s$, 'count', 2),
    jsonb_build_object('old', $s$and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0 and i.posting_date <= v_as_of),$s$,
                       'new', regexp_replace($s$and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0 and i.posting_date <= v_as_of
      union all
      select rc.customer_id, c.customer_name, null::date,
             -(rc.transaction_amount - coalesce((select sum(a.allocated_txn_amount) from mfin.receipt_allocation a
                                                where a.receipt_id = rc.id and a.status = 'ACTIVE'), 0)) * coalesce(rc.exchange_rate, 1)
      from mfin.receipt rc join mfin.customer c on c.id = rc.customer_id
      where v_key = 'ar-aging' and rc.organization_id = v_org and rc.accounting_book_id = v_book and rc.status = 'ACTIVE'
        and rc.status_code = 'POSTED' and rc.receipt_date <= v_as_of
        and rc.transaction_amount > coalesce((select sum(a.allocated_txn_amount) from mfin.receipt_allocation a
                                             where a.receipt_id = rc.id and a.status = 'ACTIVE'), 0)
      union all
      select py.vendor_id, v.vendor_name, null::date,
             -(py.transaction_amount - coalesce((select sum(a.allocated_txn_amount) from mfin.payment_allocation a
                                                where a.payment_id = py.id and a.status = 'ACTIVE'), 0)) * coalesce(py.exchange_rate, 1)
      from mfin.payment py join mfin.vendor v on v.id = py.vendor_id
      where v_key = 'ap-aging' and py.organization_id = v_org and py.accounting_book_id = v_book and py.status = 'ACTIVE'
        and py.status_code = 'POSTED' and py.payment_date <= v_as_of
        and py.transaction_amount > coalesce((select sum(a.allocated_txn_amount) from mfin.payment_allocation a
                                             where a.payment_id = py.id and a.status = 'ACTIVE'), 0)),$s$, E'\r?\n', E'\r\n', 'g'), 'count', 1),
    jsonb_build_object('old', $s$sum(case when v_as_of - due_date > 90 then amt else 0 end) d4,$s$,
                       'new', regexp_replace($s$sum(case when v_as_of - due_date > 90 then amt else 0 end) d4,
             sum(case when due_date is null then amt else 0 end) unapp,$s$, E'\r?\n', E'\r\n', 'g'), 'count', 1),
    jsonb_build_object('old', $s$'d90p', round(b.d4, 2), 'total', round(b.tot, 2)$s$,
                       'new', $s$'d90p', round(b.d4, 2), 'unapplied', round(b.unapp, 2), 'total', round(b.tot, 2)$s$, 'count', 1),
    jsonb_build_object('old', $s$'d90p', round(coalesce(sum(b.d4), 0), 2), 'total', round(coalesce(sum(b.tot), 0), 2)$s$,
                       'new', $s$'d90p', round(coalesce(sum(b.d4), 0), 2), 'unapplied', round(coalesce(sum(b.unapp), 0), 2), 'total', round(coalesce(sum(b.tot), 0), 2)$s$, 'count', 1),
    jsonb_build_object('old', $s$· days past due date',$s$,
                       'new', regexp_replace($s$· days past due date'
                        || case when exists (select 1 from jsonb_array_elements(v_rows) e where e->>'key' <> 'total'
                                             and coalesce((e->'cells'->>'unapplied')::numeric, 0) <> 0)
                                then ' · unapplied receipts/payments shown as credits' else '' end,$s$, E'\r?\n', E'\r\n', 'g'), 'count', 1)), 'P11c');
  if v <> '3c8be2e0ee1696e8e5e3fa81d942e4ae' then raise exception 'P11c: fn_mfin_run_report came out as %, not the expected body. Nothing was changed.', v; end if;
end $$;

-- ============================================================================
-- PART 3 — Postcheck.
-- ============================================================================
do $$
declare v_fn record;
begin
  select f.prosecdef, f.proconfig, md5(f.prosrc) m, pg_get_userbyid(f.proowner) owner into v_fn
  from pg_proc f where f.oid = 'mfin.fn_mfin_run_report(text,jsonb)'::regprocedure;
  if v_fn.m <> '3c8be2e0ee1696e8e5e3fa81d942e4ae' then raise exception 'P11c postcheck: body md5 is %.', v_fn.m; end if;
  if not v_fn.prosecdef then raise exception 'P11c postcheck: fn_mfin_run_report is no longer SECURITY DEFINER.'; end if;
  if v_fn.proconfig is null or not exists (select 1 from unnest(v_fn.proconfig) c where c like 'search_path=%') then
    raise exception 'P11c postcheck: fn_mfin_run_report lost its fixed search_path.';
  end if;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_run_report(text,jsonb)', 'EXECUTE')
     or has_function_privilege('anon', 'mfin.fn_mfin_run_report(text,jsonb)', 'EXECUTE') then
    raise exception 'P11c postcheck: grants changed (authenticated must execute, anon must not).';
  end if;
  raise notice 'P11c applied: fn_mfin_run_report % (owner %); AR / AP ageing reads POSTED documents and shows unapplied cash.', v_fn.m, v_fn.owner;
end $$;

drop function pg_temp.p11c_rewrite(regprocedure, text, jsonb, text);
notify pgrst, 'reload schema';
commit;
