-- Druthion One / MFin P12 — Collections: POSTED invoices only; unapplied receipts reported beside them.
-- ⚠️ PROPOSED. NOT APPLIED TO PRODUCTION BY THIS SESSION. Uday applies it in the Supabase SQL Editor, once.
-- ✅ APPLIED to production 2026-10-30 by the owner. Verified read-only:
--    docs/mfin-playbook/reports/evidence/2026-10-30/p0_deployment_verification_2026-10-30.md.
--    Not yet recorded as a migration (supabase/ats-adoption/migration-record/README.md).
-- Rollback: supabase/ats-adoption/rollbacks/mfin_p12_collections_posted_and_unapplied_PROPOSED_rollback.sql
-- md5 check (read-only, run FIRST): supabase/ats-adoption/mfin_p12_md5_QUERY.sql
-- Test:     supabase/ats-adoption/mfin_p11_ledger_reports_TEST.sql check 11 (applies this file inside its own rolled-back
--           transaction when it is not live yet)
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
--
-- ============================================================================
-- TWO LIVE FUNCTIONS (Money In → Collections: the list and the KPI band)
-- ============================================================================
--   mfin.fn_mfin_collections_summary(jsonb)  before 608c97a1ce7585a2e973df3ea01bfc7c (CRLF) / ca935fd37776d34cf203bed0041e723b (LF)
--                                            after  88c93f6d333befbf9b4c80869dc91fa6 (CRLF) / cc5c198e4dcf2b18a2e1ffa59512a567 (LF)
--   mfin.fn_mfin_list_collections(jsonb)     before b20e69c0a5a44c9199fbc09ff2d05313 (CRLF) / bfff20b198908754baaeb8e44dc9ea73 (LF)
--                                            after  7f47244e92224c95083aae42e36a54ed (CRLF) / 6a5b6fb6ac692e604082e839f0279a48 (LF)
--   Both were created by 20260930232000 and never rewritten since (20261013200000 only names them as callers of
--   fn_mfin_resolve_book). Whether production holds them with CRLF or LF line endings is not recorded, so both md5s
--   of the repository's text are pinned and the substitutions follow the live body's line endings. Any other body: refused.
--
-- ============================================================================
-- THE DEFECTS (the same two P11c fixes in the ageing; P12-001 / P12-002)
-- ============================================================================
--   D1  Both read every ACTIVE ar_invoice with an outstanding amount — any status_code — so an UNPOSTED (DRAFT) invoice is
--       chased in the list and counted in the band while the ledger does not have it.
--   D2  The band totals open invoices only: an unapplied receipt (already Cr AR at posting; allocations post nothing —
--       fn_mfin_post_document, 20260930231000) is invisible, so the band overstates what customers owe by the unapplied
--       cash (org 221: 35,920).
--
-- ============================================================================
-- THE FIX — additive; no existing field changes meaning except that drafts leave it
-- ============================================================================
--   fn_mfin_list_collections     `and i.status_code = 'POSTED'`. It lists INVOICES; unapplied receipts are not rows here.
--   fn_mfin_collections_summary  `and i.status_code = 'POSTED'`, and three NEW keys:
--       unappliedReceipts       Σ unapplied POSTED receipts dated today or earlier (transaction amount − Σ ACTIVE allocations)
--       unappliedReceiptCount   how many
--       netOutstanding          totalOutstanding − unappliedReceipts  (what customers owe net of cash already received)
--     totalOutstanding, overdueAmount, invoiceCount and buckets keep their meaning (open POSTED invoices).
--   Same conventions as the existing band, deliberately: organization-wide (every book), transaction amounts, today =
--   current_date. Those three are separate, pre-existing limitations — listed in the P12 report, not changed here.
--
-- RULES: one transaction; lock_timeout; named preflight; SECURITY DEFINER, search_path, owner and grants kept
-- (CREATE OR REPLACE of each function's own definition); no grant, role or data change; postcheck; NOTIFY pgrst.

begin;
set local lock_timeout = '5s';

create or replace function pg_temp.p12_rewrite(p_fn regprocedure, p_pins jsonb, p_subs jsonb, p_label text)
returns text
language plpgsql
as $$
-- Like C16-2's rewrite, for a body whose line endings are not known in advance: the live body is the repository's text
-- either with CRLF or with LF line endings (both md5s are pinned); every substitution's newlines are made to match it.
declare v_def text; v_src text; s jsonb; v_n int; v_eol text; v_kind text; v_old text; v_new text;
begin
  select prosrc into v_src from pg_proc where oid = p_fn;
  v_kind := case when position(chr(13) in v_src) > 0 then 'crlf' else 'lf' end;
  v_eol := case v_kind when 'crlf' then E'\r\n' else E'\n' end;
  if md5(v_src) <> p_pins->v_kind->>'before' then
    raise exception '% (drift): % body md5 is % (%), expected %. Nothing was changed.', p_label, p_fn, md5(v_src), v_kind, p_pins->v_kind->>'before';
  end if;
  v_def := pg_get_functiondef(p_fn);
  for s in select * from jsonb_array_elements(p_subs) loop
    v_old := regexp_replace(s->>'old', E'\r?\n', v_eol, 'g');
    v_new := regexp_replace(s->>'new', E'\r?\n', v_eol, 'g');
    v_n := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
    if v_n <> (s->>'count')::int then
      raise exception '% (drift): in %, "%" occurs % time(s), expected %. Nothing was changed.', p_label, p_fn, s->>'old', v_n, s->>'count';
    end if;
    v_def := replace(v_def, v_old, v_new);
  end loop;
  execute v_def;
  select md5(prosrc) into v_src from pg_proc where oid = p_fn;
  if v_src <> p_pins->v_kind->>'after' then
    raise exception '%: % came out as %, not the expected % body. Nothing was changed.', p_label, p_fn, v_src, v_kind;
  end if;
  return v_src;
end $$;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_missing text;
begin
  if to_regprocedure('mfin.fn_mfin_list_collections(jsonb)') is null or to_regprocedure('mfin.fn_mfin_collections_summary(jsonb)') is null then
    raise exception 'P12 preflight: fn_mfin_list_collections(jsonb) / fn_mfin_collections_summary(jsonb) not found. Nothing was changed.';
  end if;
  select string_agg(t || '.' || c, ', ') into v_missing from (values
    ('ar_invoice', 'status_code'), ('receipt', 'transaction_amount'), ('receipt', 'receipt_date'), ('receipt', 'status'),
    ('receipt', 'status_code'), ('receipt', 'organization_id'), ('receipt_allocation', 'receipt_id'),
    ('receipt_allocation', 'allocated_txn_amount'), ('receipt_allocation', 'status')) x(t, c)
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = x.t and ic.column_name = x.c);
  if v_missing is not null then raise exception 'P12 preflight (drift): column(s) missing: %. Nothing was changed.', v_missing; end if;
end $$;

-- ============================================================================
-- PART 2 — The rewrites (md5-pinned before and after; every substitution count pinned).
-- ============================================================================
do $$
begin
  perform pg_temp.p12_rewrite('mfin.fn_mfin_list_collections(jsonb)'::regprocedure,
    jsonb_build_object('crlf', jsonb_build_object('before', 'b20e69c0a5a44c9199fbc09ff2d05313', 'after', '7f47244e92224c95083aae42e36a54ed'),
                             'lf',   jsonb_build_object('before', 'bfff20b198908754baaeb8e44dc9ea73', 'after', '6a5b6fb6ac692e604082e839f0279a48')),
    jsonb_build_array(
    jsonb_build_object('old', $s$where i.organization_id = v_org and i.status = 'ACTIVE' and i.outstanding_txn_amount > 0$s$,
                       'new', $s$where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0$s$, 'count', 1)), 'P12');
  perform pg_temp.p12_rewrite('mfin.fn_mfin_collections_summary(jsonb)'::regprocedure,
    jsonb_build_object('crlf', jsonb_build_object('before', '608c97a1ce7585a2e973df3ea01bfc7c', 'after', '88c93f6d333befbf9b4c80869dc91fa6'),
                             'lf',   jsonb_build_object('before', 'ca935fd37776d34cf203bed0041e723b', 'after', 'cc5c198e4dcf2b18a2e1ffa59512a567')),
    jsonb_build_array(
    jsonb_build_object('old', $s$from mfin.ar_invoice i where i.organization_id = v_org and i.status = 'ACTIVE' and i.outstanding_txn_amount > 0)$s$,
                       'new', $s$from mfin.ar_invoice i where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0),
  u as (
    select (rc.transaction_amount - coalesce((select sum(a.allocated_txn_amount) from mfin.receipt_allocation a
                                              where a.receipt_id = rc.id and a.status = 'ACTIVE'), 0)) amt
    from mfin.receipt rc
    where rc.organization_id = v_org and rc.status = 'ACTIVE' and rc.status_code = 'POSTED' and rc.receipt_date <= current_date
      and rc.transaction_amount > coalesce((select sum(a.allocated_txn_amount) from mfin.receipt_allocation a
                                            where a.receipt_id = rc.id and a.status = 'ACTIVE'), 0))$s$, 'count', 1),
    jsonb_build_object('old', $s$'invoiceCount', (select count(*) from c),$s$,
                       'new', $s$'invoiceCount', (select count(*) from c),
    'unappliedReceipts', coalesce((select sum(amt) from u), 0),
    'unappliedReceiptCount', (select count(*) from u),
    'netOutstanding', coalesce((select sum(amt) from c), 0) - coalesce((select sum(amt) from u), 0),$s$, 'count', 1)), 'P12');
end $$;

-- ============================================================================
-- PART 3 — Postcheck.
-- ============================================================================
do $$
declare v_fn record;
begin
  for v_fn in select f.oid, f.prosecdef, f.proconfig, f.prosrc from pg_proc f
              where f.oid in ('mfin.fn_mfin_list_collections(jsonb)'::regprocedure, 'mfin.fn_mfin_collections_summary(jsonb)'::regprocedure) loop
    if not v_fn.prosecdef then raise exception 'P12 postcheck: % is no longer SECURITY DEFINER.', v_fn.oid::regprocedure; end if;
    if v_fn.proconfig is null or not exists (select 1 from unnest(v_fn.proconfig) c where c like 'search_path=%') then
      raise exception 'P12 postcheck: % lost its fixed search_path.', v_fn.oid::regprocedure;
    end if;
    if position('i.status_code = ''POSTED''' in v_fn.prosrc) = 0 then raise exception 'P12 postcheck: % has no POSTED filter.', v_fn.oid::regprocedure; end if;
    if not has_function_privilege('authenticated', v_fn.oid, 'EXECUTE') or has_function_privilege('anon', v_fn.oid, 'EXECUTE') then
      raise exception 'P12 postcheck: grants changed on % (authenticated must execute, anon must not).', v_fn.oid::regprocedure;
    end if;
  end loop;
  raise notice 'P12 applied: Collections lists POSTED invoices only; the band reports unapplied receipts and the net receivable.';
end $$;

drop function pg_temp.p12_rewrite(regprocedure, jsonb, jsonb, text);
notify pgrst, 'reload schema';
commit;
