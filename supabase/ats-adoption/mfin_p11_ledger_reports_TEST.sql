-- P11 — Ledger to financial reports (MFIN-007, MFIN-019, AR/AP part of MFIN-005). ROLLED-BACK TEST.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- ============================================================================
-- WHAT YOU WILL SEE, AND WHY IT IS AN "ERROR"
-- ============================================================================
-- The SQL Editor shows only the last statement's result and the last statement must be ROLLBACK, so the
-- result arrives as an exception (which also guarantees the rollback):
--   ERROR: PASSED: P11 ledger to reports (rolled back, nothing saved). REPORT: {...}
--   ERROR: FAILED: check N — <what was expected, and what was found>
-- The PASSED report also carries "notRun" (a check that could not run, with the reason) and "p11c" (whether the
-- P11c ageing body was already live, or applied inside this rolled-back test only). Read both.
--
-- ⚠️ P11c. Checks 9 and 10 need the P11c ageing (POSTED documents only; unapplied cash as credits). If production still
--    runs the pre-P11c body (md5 8701a512b87cda0a27ff06916c97ddf5), STEP 0b applies P11c INSIDE THIS TRANSACTION — the same
--    pinned substitutions as mfin_p11c_ageing_posted_and_unapplied_PROPOSED.sql — and the final ROLLBACK undoes it.
--    So this test can be run BEFORE the PROPOSED (to prove it) and after it (to confirm it). Any other body: it stops.
-- ⚠️ P12. Check 11 needs the P12 Collections bodies (mfin_p12_collections_posted_and_unapplied_PROPOSED.sql). STEP 0b
--    applies them the same way when production still runs the pre-P12 bodies (CRLF or LF), and reports which it did.
--
-- ============================================================================
-- THE SCENARIO (decision register, Prompt 11) — org 221 Zappos (Test), one INR book, no tax
-- ============================================================================
--   D = the start of the first OPEN accounting period (3+ weeks) of the Zappos legal entity that owns
--       C8z's bank account, + 3 days. Every document is dated inside that period.
--   D+1  capital 20,000 -> bank                 postgres, mfin.fn_mfin_write_journal   Dr bank      Cr 3900
--   D+2  customer invoice 10,000                Riley, fn_mfin_create_ar_invoice       Dr AR        Cr revenue
--   D+3  vendor bill 7,000 = 4,000 + 3,000      Riley, fn_mfin_create_ap_invoice       Dr 2 expense accounts  Cr AP
--   D+5  receipt 4,000, applied to the invoice  Riley, fn_mfin_create_receipt + _allocate_receipt
--   D+8  receipt 2,000, applied to the invoice  Riley, same
--   D+9  payment 3,000, applied to the bill     Riley, fn_mfin_create_payment + _allocate_payment
--   D+10 bank charge 100                        postgres, mfin.fn_mfin_write_journal   Dr expense 1 Cr bank
--   The invoice and both bill lines carry ONE fresh project.
-- Expected: bank 22,900; AR 4,000; AP 4,000; revenue 10,000; expenses 7,100; net profit 2,900;
--           assets 26,900 = liabilities 4,000 + equity incl. profit 22,900; TB debits = credits = 34,000.
--
-- Fresh rows, every one rolled back: a copy of C8z's bank GL account (1010) as the bank account, a copy of an
-- org-221 customer, vendor and project. pg_temp.p11_clone renews the id and EVERY text column that appears in a
-- unique index of the table, so no copy can collide with a production uniqueness rule.
--
-- ⚠️ POSTING (P11b). Documents post through DEFERRABLE INITIALLY DEFERRED constraint triggers "at commit"
--    (trg_mfin_post_ar_invoice / _ap_invoice / _receipt / _payment → fn_mfin_post_on_commit → fn_mfin_post_document;
--    trg_mfin_post_ar_credit_note → fn_mfin_post_credit_note_on_commit). This test never commits, so right AFTER
--    each create RPC returns it runs pg_temp.p11_commit_point() (`set constraints all immediate`, then the
--    INITIALLY DEFERRED ones back to deferred) — which fires
--    that document's pending posting now, when its lines and totals exist, exactly as COMMIT would.
--    ⚠️ NEVER set them IMMEDIATE before the create call: the RPC inserts the header FIRST and the lines AFTER, an
--    IMMEDIATE trigger fires on the bare header, fn_mfin_post_document sees "a zero document" and posts nothing —
--    the document stays DRAFT (the first live run: "invoice DRAFT outstanding 4000; bill DRAFT outstanding 4000").
--    The invoice and the bill are posted before any receipt or payment is created, as separate transactions
--    would in real use, and every document is asserted POSTED with its journal before the scenario goes on.
--
-- ============================================================================
-- THE CHECKS — every figure is the DELTA (after minus before) of what mfin.fn_mfin_run_report returns,
-- the function the report screens call (services/mfin-ledger.gateway.ts → fn_mfin_run_report)
-- ============================================================================
--   1  Trial balance: the per-account balance changes sum to +34,000 debit and −34,000 credit; the TB balances.
--   2  Balance sheet: bank +22,900, AR +4,000, AP +4,000; Δassets 26,900 = Δliabilities 4,000 + Δequity 22,900;
--      and assets = liabilities + equity (incl. profit) on the whole book.
--   3  Income statement: revenue +10,000, expenses +7,100, net income +2,900.
--   4  AR ageing: the fresh customer shows 4,000, in the bucket its due date implies; AP ageing: the vendor 4,000.
--   5  Every trial-balance account delta equals the sum of this test's own posted journal lines on that account
--      (no double counting: the revenue account moves by 10,000, not by invoice + receipts).
--   6  A 1,000 credit note on the invoice: AR −1,000, revenue −1,000, the customer's ageing −1,000.
--   7  Cross-entity: the other Zappos book (BT001, legal entity MT001) reports exactly what it did before.
--   8  Project margin: the fresh project shows revenue 10,000, cost 7,000 (two expense accounts), margin 3,000.
--   9  A DRAFT invoice (777, its posting left pending) is NOT in the AR ageing, and the ledger does not move (P11c D1).
--  10  A 500 receipt left unapplied shows as −500 in the customer's Unapplied column; the customer's ageing total and the
--      ageing Total row move by −500, exactly as the AR control account does (P11c D2).
--  11  Collections (P12): the band's unappliedReceipts rises by 500 (count +1) and netOutstanding falls by 500; the DRAFT
--      777 leaves totalOutstanding unchanged and never appears in the customer's collections list.
--
-- ============================================================================
-- FUNCTION BODIES (call, never redefine)
-- ============================================================================
--   In the repository: fn_mfin_run_report (20260930232000, rewritten by substitution in 20261025171500 C14b-7a
--   and 20261025172000 C16-2), fn_mfin_gl_lines (20260930232000), fn_mfin_create_ar/ap_invoice (wrappers
--   20260930239000 over the cores), fn_mfin_create_receipt / _payment (wrappers 20260930239000 over
--   20260916100000), fn_mfin_allocate_receipt / _payment, fn_mfin_create_ar_credit_note (20260930233000),
--   fn_mfin_write_journal, fn_mfin_next_journal_number. Their LIVE bodies are whatever production holds; this
--   test asserts outcomes only.
--   NOT in the repository: mfin_mcp.t_trial_balance / t_balance_sheet / t_income_statement / t_aging. The screens
--   do not call them, so this test does not either.

begin;

-- ⚠️ The posting triggers stay DEFERRED here (see ⚠️ POSTING): they are fired after each create, never before.

-- ============================================================================
-- STEP 0 — transaction-local helpers.
-- ============================================================================
create or replace function pg_temp.p11_as(p_uid text) returns void language sql as $f$
  select set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true),
         set_config('request.jwt.claim.sub', p_uid, true);
$f$;

-- Copies one row of p_table with a new id; every text column named in a unique index of the table gets
-- " P11-<tag>" appended; p_set overrides any column. Returns the new id.
create or replace function pg_temp.p11_clone(p_table regclass, p_src uuid, p_tag text, p_set jsonb default '{}'::jsonb)
returns uuid language plpgsql as $f$
declare v_row jsonb; v_new uuid := gen_random_uuid(); c record;
begin
  execute format('select to_jsonb(t) from %s t where t.id = $1', p_table) into v_row using p_src;
  if v_row is null then raise exception 'FAILED: precondition — no row % in %.', p_src, p_table; end if;
  for c in
    select a.attname from pg_attribute a
    where a.attrelid = p_table and a.attnum > 0 and not a.attisdropped
      and a.atttypid in ('text'::regtype, 'varchar'::regtype, 'bpchar'::regtype)
      and exists (select 1 from pg_index i where i.indrelid = p_table and i.indisunique
                  and pg_get_indexdef(i.indexrelid) ~ ('\m' || a.attname || '\M'))
  loop
    if v_row->>c.attname is not null then
      v_row := jsonb_set(v_row, array[c.attname::text], to_jsonb(left(v_row->>c.attname, 40) || ' P11-' || p_tag));
    end if;
  end loop;
  v_row := v_row || jsonb_build_object('id', v_new) || p_set;
  if v_row ? 'created_at' then v_row := v_row || jsonb_build_object('created_at', now(), 'updated_at', now()); end if;
  execute format('insert into %s select (jsonb_populate_record(null::%s, $1)).*', p_table, p_table) using v_row;
  return v_new;
end $f$;

-- What COMMIT does to deferred work, without committing (P11b): `set constraints all immediate` fires every
-- pending deferred trigger now — the document's posting, with its lines and totals in place — and then exactly
-- the constraints DECLARED initially deferred go back to deferred. ⚠️ Not `set constraints all deferred`: that
-- would also defer constraints production declares DEFERRABLE INITIALLY IMMEDIATE, and the rest of this test
-- would then run under rules production does not.
create or replace function pg_temp.p11_commit_point() returns void language plpgsql as $f$
declare v_names text;
begin
  set constraints all immediate;
  select string_agg(distinct format('%I.%I', n.nspname, c.conname), ', ') into v_names
  from pg_constraint c join pg_namespace n on n.oid = c.connamespace
  where c.condeferrable and c.condeferred;
  if v_names is not null then execute 'set constraints ' || v_names || ' deferred'; end if;
end $f$;

-- As postgres: fails precisely unless the document is POSTED with its journal (P11b).
create or replace function pg_temp.p11_assert_posted(p_table regclass, p_id uuid, p_label text)
returns void language plpgsql as $f$
declare v_status text; v_je uuid;
begin
  execute format('select status_code, posted_journal_entry_id from %s where id = $1', p_table) into v_status, v_je using p_id;
  if v_status is distinct from 'POSTED' or v_je is null then
    raise exception 'FAILED: scenario — % did not post: %', p_label,
      coalesce(v_status, 'no such row') || coalesce(' / journal ' || v_je::text, ' / no journal');
  end if;
end $f$;

-- A report row's cell, as a number (0 when the row is absent: the report omits zero-balance rows).
create or replace function pg_temp.p11_cell(p_rep jsonb, p_key text, p_cell text) returns numeric language sql immutable as $f$
  select coalesce((select (r->'cells'->>p_cell)::numeric from jsonb_array_elements(p_rep->'rows') r where r->>'key' = p_key limit 1), 0);
$f$;

-- Trial balance as { account_id: debit − credit }, without the Total row.
create or replace function pg_temp.p11_tb(p_rep jsonb) returns jsonb language sql immutable as $f$
  select coalesce(jsonb_object_agg(r->>'key', coalesce((r->'cells'->>'debit')::numeric, 0) - coalesce((r->'cells'->>'credit')::numeric, 0)), '{}'::jsonb)
  from jsonb_array_elements(p_rep->'rows') r where r->>'key' <> 'total';
$f$;

-- { account_id: after − before } for every account that moved.
create or replace function pg_temp.p11_tb_delta(p_before jsonb, p_after jsonb) returns jsonb language sql immutable as $f$
  select coalesce(jsonb_object_agg(k, d), '{}'::jsonb) from (
    select k, coalesce((p_after->>k)::numeric, 0) - coalesce((p_before->>k)::numeric, 0) d
    from (select jsonb_object_keys(p_before) k union select jsonb_object_keys(p_after)) ks) x
  where d <> 0;
$f$;

-- Every report the checks read, for one book, at one as-of date, as the user whose claims are set.
create or replace function pg_temp.p11_reports(p_book_code text) returns jsonb language plpgsql as $f$
declare q jsonb := jsonb_build_object('bookCode', p_book_code, 'asOf', current_setting('p11.as_of'),
                                      'dateFrom', current_setting('p11.from'), 'dateTo', current_setting('p11.as_of'));
begin
  return jsonb_build_object(
    'tb', mfin.fn_mfin_run_report('trial-balance', q), 'bs', mfin.fn_mfin_run_report('balance-sheet', q),
    'is', mfin.fn_mfin_run_report('income-statement', q), 'ar', mfin.fn_mfin_run_report('ar-aging', q),
    'ap', mfin.fn_mfin_run_report('ap-aging', q), 'pm', mfin.fn_mfin_run_report('project-margin', q));
end $f$;

-- ============================================================================
-- STEP 0b — as postgres: the P11c ageing body (live already, or applied here and rolled back with everything else).
-- ============================================================================
create or replace function pg_temp.p11_p11c_rewrite(p_fn regprocedure, p_md5 text, p_subs jsonb, p_label text)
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

do $$
declare v text := (select md5(prosrc) from pg_proc where oid = 'mfin.fn_mfin_run_report(text,jsonb)'::regprocedure);
begin
  if v = '3c8be2e0ee1696e8e5e3fa81d942e4ae' then
    perform set_config('p11.p11c', 'live (P11c applied in production)', true);
  elsif v = '8701a512b87cda0a27ff06916c97ddf5' then
    v := pg_temp.p11_p11c_rewrite('mfin.fn_mfin_run_report(text,jsonb)'::regprocedure, '8701a512b87cda0a27ff06916c97ddf5', jsonb_build_array(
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
                                then ' · unapplied receipts/payments shown as credits' else '' end,$s$, E'\r?\n', E'\r\n', 'g'), 'count', 1)), 'P11 TEST / P11c');
    if v <> '3c8be2e0ee1696e8e5e3fa81d942e4ae' then raise exception 'FAILED: precondition — P11c applied inside the test came out as %.', v; end if;
    perform set_config('p11.p11c', 'applied inside this rolled-back test only (production still runs the pre-P11c body)', true);
  else
    raise exception 'FAILED: precondition — mfin.fn_mfin_run_report is %, neither the pre-P11c (%) nor the P11c (%) body.', v, '8701a512b87cda0a27ff06916c97ddf5', '3c8be2e0ee1696e8e5e3fa81d942e4ae';
  end if;
end $$;

create or replace function pg_temp.p11_p12_rewrite(p_fn regprocedure, p_pins jsonb, p_subs jsonb, p_label text)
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

do $$
declare c record; v text; v_kind text; v_pins jsonb; v_done text := '';
begin
  for c in select * from (values
      ('mfin.fn_mfin_list_collections(jsonb)'::regprocedure, jsonb_build_object('crlf', jsonb_build_object('before', 'b20e69c0a5a44c9199fbc09ff2d05313', 'after', '7f47244e92224c95083aae42e36a54ed'),
                               'lf',   jsonb_build_object('before', 'bfff20b198908754baaeb8e44dc9ea73', 'after', '6a5b6fb6ac692e604082e839f0279a48')), jsonb_build_array(
    jsonb_build_object('old', $s$where i.organization_id = v_org and i.status = 'ACTIVE' and i.outstanding_txn_amount > 0$s$,
                       'new', $s$where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0$s$, 'count', 1))),
      ('mfin.fn_mfin_collections_summary(jsonb)'::regprocedure, jsonb_build_object('crlf', jsonb_build_object('before', '608c97a1ce7585a2e973df3ea01bfc7c', 'after', '88c93f6d333befbf9b4c80869dc91fa6'),
                               'lf',   jsonb_build_object('before', 'ca935fd37776d34cf203bed0041e723b', 'after', 'cc5c198e4dcf2b18a2e1ffa59512a567')), jsonb_build_array(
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
    'netOutstanding', coalesce((select sum(amt) from c), 0) - coalesce((select sum(amt) from u), 0),$s$, 'count', 1)))
    ) x(fn, pins, subs)
  loop
    select md5(prosrc), case when position(chr(13) in prosrc) > 0 then 'crlf' else 'lf' end into v, v_kind from pg_proc where oid = c.fn;
    if v = c.pins->v_kind->>'after' then
      v_done := v_done || format('%s live; ', c.fn);
    elsif v = c.pins->v_kind->>'before' then
      perform pg_temp.p11_p12_rewrite(c.fn, c.pins, c.subs, 'P11 TEST / P12');
      v_done := v_done || format('%s applied inside this rolled-back test only; ', c.fn);
    else
      raise exception 'FAILED: precondition — % is % (%), neither the pre-P12 nor the P12 body.', c.fn, v, v_kind;
    end if;
  end loop;
  perform set_config('p11.p12', rtrim(v_done, '; '), true);
end $$;

-- ============================================================================
-- STEP 1 — as postgres: preconditions, fresh rows, the journals that existed before.
-- ============================================================================
do $$
declare
  v_org bigint := 221; v_tag text := upper(substr(md5(random()::text), 1, 6));
  v_fixture_ba uuid := '22100000-c8c8-4c8c-8c8c-000000000001';
  v_ba mfin.bank_account; v_chart uuid; v_entity uuid; v_book uuid; v_book_code text; v_ccy text; v_other_book text;
  v_period record; v_d date; v_riley uuid; v_3900 uuid; v_rev uuid; v_exp1 uuid; v_exp2 uuid;
  v_bank uuid; v_cust uuid; v_vend uuid; v_proj uuid; v_term uuid; v_term_days int; v_method text; v_missing text;
begin
  select string_agg(f, ', ') into v_missing from unnest(array[
    'mfin.fn_mfin_run_report(text,jsonb)', 'mfin.fn_mfin_create_ar_invoice(jsonb,jsonb)', 'mfin.fn_mfin_create_ap_invoice(jsonb,jsonb)',
    'mfin.fn_mfin_create_receipt(jsonb)', 'mfin.fn_mfin_allocate_receipt(jsonb)', 'mfin.fn_mfin_create_payment(jsonb)',
    'mfin.fn_mfin_allocate_payment(jsonb)', 'mfin.fn_mfin_create_ar_credit_note(jsonb,jsonb)',
    'mfin.fn_mfin_write_journal(bigint,uuid,date,text,text,text,text,jsonb,uuid,boolean)', 'mfin.fn_mfin_next_journal_number(bigint,text,date)']) f
  where to_regprocedure(f) is null;
  if v_missing is not null then raise exception 'FAILED: precondition — not live: %.', v_missing; end if;

  -- The Zappos book that owns C8z's bank account; its chart and the accounts the scenario needs.
  select * into v_ba from mfin.bank_account where id = v_fixture_ba and organization_id = v_org;
  if v_ba.id is null then raise exception 'FAILED: precondition — C8z''s bank account is not in org 221.'; end if;
  v_entity := v_ba.legal_entity_id;
  select chart_of_accounts_id into v_chart from mfin.account where id = v_ba.gl_account_id;
  select ab.id, ab.book_code, ab.functional_currency_code into v_book, v_book_code, v_ccy from mfin.accounting_book ab
  where ab.organization_id = v_org and ab.legal_entity_id = v_entity and ab.book_type = 'PRIMARY' and ab.status = 'ACTIVE';
  if v_book is null then raise exception 'FAILED: precondition — no ACTIVE PRIMARY book for the Zappos legal entity.'; end if;
  select ab.book_code into v_other_book from mfin.accounting_book ab
  where ab.organization_id = v_org and ab.legal_entity_id <> v_entity and ab.status = 'ACTIVE' and upper(btrim(ab.book_code)) = 'BT001';
  select id into v_3900 from mfin.account where chart_of_accounts_id = v_chart and btrim(account_code) = '3900';
  select id into v_rev from mfin.account where chart_of_accounts_id = v_chart and status = 'ACTIVE' and allow_posting
    and not control_account and upper(account_type_code) = 'REVENUE' order by account_code limit 1;
  select min(id::text)::uuid, max(id::text)::uuid into v_exp1, v_exp2 from (
    select id from mfin.account where chart_of_accounts_id = v_chart and status = 'ACTIVE' and allow_posting
      and not control_account and not reconciliation_required and upper(account_type_code) = 'EXPENSE' order by account_code limit 2) x;
  if v_3900 is null or v_rev is null or v_exp1 is null or v_exp1 = v_exp2 then
    raise exception 'FAILED: precondition — the Zappos chart needs 3900, one posting REVENUE account and two posting EXPENSE accounts (found 3900 %, revenue %, expense % / %).',
      v_3900, v_rev, v_exp1, v_exp2;
  end if;
  select ap.start_date, ap.end_date, ap.id into v_period from mfin.accounting_period ap
  join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
  where fc.legal_entity_id = v_entity and ap.status_code = 'OPEN' and ap.end_date - ap.start_date >= 20
  order by ap.start_date limit 1;
  if v_period.id is null then raise exception 'FAILED: precondition — the Zappos legal entity has no OPEN accounting period of 3+ weeks.'; end if;
  v_d := v_period.start_date + 3;

  select id into v_riley from auth.users where lower(email) = 'riley.testadmin@amazon.com';
  if v_riley is null then raise exception 'FAILED: precondition — riley.testadmin@amazon.com not found.'; end if;
  perform pg_temp.p11_as(v_riley::text);
  if admin.fn_caller_organization_id() is distinct from v_org or admin.fn_session_must_change_password() is true then
    raise exception 'FAILED: precondition — Riley''s active organization must be 221 with no password change pending (it is %).', admin.fn_caller_organization_id();
  end if;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);

  -- A payment method production already uses here (the server stores the code; it does not list them).
  select payment_method_code into v_method from (
    select payment_method_code from mfin.receipt where organization_id = v_org
    union all select payment_method_code from mfin.payment where organization_id = v_org) m
  where payment_method_code is not null limit 1;
  v_method := coalesce(v_method, 'WIRE');

  -- Fresh rows.
  v_bank := pg_temp.p11_clone('mfin.account', v_ba.gl_account_id, v_tag, jsonb_build_object('account_name', 'P11 TEST bank ' || v_tag));
  select pg_temp.p11_clone('mfin.customer', c.id, v_tag) into v_cust from mfin.customer c
  where c.organization_id = v_org order by c.id limit 1;
  select pg_temp.p11_clone('mfin.vendor', v.id, v_tag) into v_vend from mfin.vendor v
  where v.organization_id = v_org order by v.id limit 1;
  -- The project points at the fresh customer: a project carries a customer_id, and invoicing one customer on
  -- another customer's project is not this test's subject.
  select pg_temp.p11_clone('mfin.project', p.id, v_tag, jsonb_build_object('customer_id', v_cust)) into v_proj from mfin.project p
  where p.organization_id = v_org and p.legal_entity_id = v_entity and v_cust is not null order by p.id limit 1;
  if v_cust is null or v_vend is null or v_proj is null then
    raise exception 'FAILED: precondition — org 221 needs a customer, a vendor and a project of the Zappos legal entity to copy (customer %, vendor %, project %).', v_cust, v_vend, v_proj;
  end if;
  select pt.id, pt.due_days into v_term, v_term_days from mfin.payment_term pt
  where pt.id = (select payment_term_id from mfin.customer where id = v_cust);
  if v_term is null then
    select pt.id, pt.due_days into v_term, v_term_days from mfin.payment_term pt where pt.organization_id = v_org and pt.due_days is not null order by pt.due_days limit 1;
  end if;
  if v_term is null then raise exception 'FAILED: precondition — no payment term with due days in org 221.'; end if;

  -- Check 5's baseline: every journal that existed before this test.
  create temp table p11_before_je on commit drop as select id from mfin.journal_entry where organization_id = v_org;

  perform set_config('p11.org', v_org::text, true);
  perform set_config('p11.tag', v_tag, true);
  perform set_config('p11.riley', v_riley::text, true);
  perform set_config('p11.entity', v_entity::text, true);
  perform set_config('p11.book', v_book::text, true);
  perform set_config('p11.book_code', v_book_code, true);
  perform set_config('p11.other_book', coalesce(v_other_book, ''), true);
  perform set_config('p11.period', v_period.id::text, true);
  perform set_config('p11.from', v_period.start_date::text, true);
  perform set_config('p11.as_of', least(v_period.end_date, v_d + 25)::text, true);
  perform set_config('p11.d', v_d::text, true);
  perform set_config('p11.term', v_term::text, true);
  perform set_config('p11.term_days', v_term_days::text, true);
  perform set_config('p11.method', v_method, true);
  perform set_config('p11.bank', v_bank::text, true);
  perform set_config('p11.equity', v_3900::text, true);
  perform set_config('p11.rev', v_rev::text, true);
  perform set_config('p11.exp1', v_exp1::text, true);
  perform set_config('p11.exp2', v_exp2::text, true);
  perform set_config('p11.cust', v_cust::text, true);
  perform set_config('p11.vend', v_vend::text, true);
  perform set_config('p11.proj', v_proj::text, true);
  -- The control accounts the documents post to: the party's own, else the chart's 1100 / 2000.
  perform set_config('p11.ar_acct', coalesce((select receivable_account_id::text from mfin.customer where id = v_cust),
    (select id::text from mfin.account where chart_of_accounts_id = v_chart and btrim(account_code) = '1100'), ''), true);
  perform set_config('p11.ap_acct', coalesce((select payable_account_id::text from mfin.vendor where id = v_vend),
    (select id::text from mfin.account where chart_of_accounts_id = v_chart and btrim(account_code) = '2000'), ''), true);
  if current_setting('p11.ar_acct') = '' or current_setting('p11.ap_acct') = '' then
    raise exception 'FAILED: precondition — no receivable / payable control account for the fresh customer / vendor.';
  end if;
  perform set_config('p11.report', jsonb_build_object(
    'scenario', jsonb_build_object('book', v_book_code, 'currency', v_ccy, 'dayD', v_d, 'asOf', least(v_period.end_date, v_d + 25),
      'bankGl', v_bank, 'customer', v_cust, 'vendor', v_vend, 'project', v_proj, 'revenueAccount', v_rev,
      'expenseAccounts', jsonb_build_array(v_exp1, v_exp2), 'paymentMethod', v_method, 'otherBook', v_other_book),
    'p11c', current_setting('p11.p11c'), 'p12', current_setting('p11.p12'), 'notRun', '[]'::jsonb)::text, true);
end $$;

-- ============================================================================
-- STEP 2 — Riley: every report BEFORE (both books).
-- ============================================================================
select pg_temp.p11_as(current_setting('p11.riley'));
set local role authenticated;
do $$
begin
  begin
    perform set_config('p11.before', pg_temp.p11_reports(current_setting('p11.book_code'))::text, true);
  exception when others then raise exception 'FAILED: precondition — Riley cannot run the reports: % %', sqlstate, sqlerrm;
  end;
  if current_setting('p11.other_book') <> '' then
    perform set_config('p11.other_before', pg_temp.p11_reports(current_setting('p11.other_book'))::text, true);
  end if;
end $$;

-- ============================================================================
-- STEP 3 — postgres: opening capital 20,000 into the bank (no document function exists for it).
-- ============================================================================
reset role;
do $$
declare v_org bigint := current_setting('p11.org')::bigint; d date := current_setting('p11.d')::date;
begin
  perform mfin.fn_mfin_write_journal(v_org, current_setting('p11.book')::uuid, d + 1, mfin.fn_mfin_next_journal_number(v_org, 'TST', d + 1),
    'GL', 'TEST_FIXTURE', 'P11 TEST opening capital (rolled back)', jsonb_build_array(
      jsonb_build_object('a', current_setting('p11.bank')::uuid, 'd', 'P11 capital', 'dr', 20000.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
      jsonb_build_object('a', current_setting('p11.equity')::uuid, 'd', 'P11 capital', 'dr', 0, 'cr', 20000.00, 'c', null, 'v', null, 'p', null)),
    current_setting('p11.riley')::uuid, false);
end $$;

-- ============================================================================
-- STEP 4a — Riley: invoice, then bill — each posted right after it is created (as its own COMMIT would).
-- ============================================================================
select pg_temp.p11_as(current_setting('p11.riley'));
set local role authenticated;
do $$
declare
  d date := current_setting('p11.d')::date; v_days int := current_setting('p11.term_days')::int;
  v_inv uuid; v_bill uuid; v_step text;
  v_common jsonb := jsonb_build_object('legalEntityId', current_setting('p11.entity'), 'accountingBookId', current_setting('p11.book'),
                                       'accountingPeriodId', current_setting('p11.period'));
begin
  v_step := 'customer invoice';
  v_inv := mfin.fn_mfin_create_ar_invoice(
    v_common || jsonb_build_object('customerId', current_setting('p11.cust'), 'paymentTermId', current_setting('p11.term'),
                                   'invoiceDate', d + 2, 'dueDate', d + 2 + v_days),
    jsonb_build_array(jsonb_build_object('description', 'P11 TEST services', 'quantity', '1', 'unitPrice', '10000', 'taxAmount', '0',
                                         'projectId', current_setting('p11.proj'), 'revenueAccountId', current_setting('p11.rev'))));
  perform pg_temp.p11_commit_point();   -- the invoice's COMMIT: post it now, lines and all
  v_step := 'vendor bill';
  v_bill := mfin.fn_mfin_create_ap_invoice(
    v_common || jsonb_build_object('vendorId', current_setting('p11.vend'), 'paymentTermId', current_setting('p11.term'),
                                   'vendorInvoiceNumber', 'P11-BILL-' || current_setting('p11.tag'),
                                   'invoiceDate', d + 3, 'dueDate', d + 3 + v_days),
    jsonb_build_array(
      jsonb_build_object('description', 'P11 TEST cost A', 'quantity', '1', 'unitPrice', '4000', 'taxAmount', '0',
                         'projectId', current_setting('p11.proj'), 'expenseOrAssetAccountId', current_setting('p11.exp1')),
      jsonb_build_object('description', 'P11 TEST cost B', 'quantity', '1', 'unitPrice', '3000', 'taxAmount', '0',
                         'projectId', current_setting('p11.proj'), 'expenseOrAssetAccountId', current_setting('p11.exp2'))));
  perform pg_temp.p11_commit_point();   -- the bill's COMMIT
  perform set_config('p11.inv', v_inv::text, true);
  perform set_config('p11.bill', v_bill::text, true);
exception when others then
  if sqlerrm like 'FAILED%' then raise; end if;
  raise exception 'FAILED: scenario — Riley''s % was refused: % %', v_step, sqlstate, sqlerrm;
end $$;

-- ============================================================================
-- STEP 4b — postgres: the invoice and the bill posted, before any receipt or payment exists.
-- ============================================================================
reset role;
do $$
begin
  perform pg_temp.p11_assert_posted('mfin.ar_invoice', current_setting('p11.inv')::uuid, 'the invoice');
  perform pg_temp.p11_assert_posted('mfin.ap_invoice', current_setting('p11.bill')::uuid, 'the bill');
end $$;

-- ============================================================================
-- STEP 4c — Riley: two receipts applied to the invoice, one payment applied to the bill — each posted right
-- after it is created, then allocated.
-- ============================================================================
select pg_temp.p11_as(current_setting('p11.riley'));
set local role authenticated;
do $$
declare
  d date := current_setting('p11.d')::date; v_inv uuid := current_setting('p11.inv')::uuid; v_bill uuid := current_setting('p11.bill')::uuid;
  v_r1 uuid; v_r2 uuid; v_pay uuid; v_step text;
  v_common jsonb := jsonb_build_object('legalEntityId', current_setting('p11.entity'), 'accountingBookId', current_setting('p11.book'),
                                       'accountingPeriodId', current_setting('p11.period'));
begin
  v_step := 'receipt 4,000';
  v_r1 := mfin.fn_mfin_create_receipt(v_common || jsonb_build_object('customerId', current_setting('p11.cust'), 'receiptDate', d + 5,
            'transactionAmount', '4000', 'paymentMethodCode', current_setting('p11.method'), 'bankOrCashAccountId', current_setting('p11.bank')));
  perform pg_temp.p11_commit_point();   -- the receipt's COMMIT
  v_step := 'allocating receipt 4,000';
  perform mfin.fn_mfin_allocate_receipt(jsonb_build_object('receiptId', v_r1, 'arInvoiceId', v_inv, 'allocationAmount', '4000', 'allocationDate', d + 5));
  v_step := 'receipt 2,000';
  v_r2 := mfin.fn_mfin_create_receipt(v_common || jsonb_build_object('customerId', current_setting('p11.cust'), 'receiptDate', d + 8,
            'transactionAmount', '2000', 'paymentMethodCode', current_setting('p11.method'), 'bankOrCashAccountId', current_setting('p11.bank')));
  perform pg_temp.p11_commit_point();
  v_step := 'allocating receipt 2,000';
  perform mfin.fn_mfin_allocate_receipt(jsonb_build_object('receiptId', v_r2, 'arInvoiceId', v_inv, 'allocationAmount', '2000', 'allocationDate', d + 8));
  v_step := 'vendor payment 3,000';
  v_pay := mfin.fn_mfin_create_payment(v_common || jsonb_build_object('vendorId', current_setting('p11.vend'), 'paymentDate', d + 9,
            'transactionAmount', '3000', 'paymentMethodCode', current_setting('p11.method'), 'bankOrCashAccountId', current_setting('p11.bank')));
  perform pg_temp.p11_commit_point();
  v_step := 'allocating payment 3,000';
  perform mfin.fn_mfin_allocate_payment(jsonb_build_object('paymentId', v_pay, 'apInvoiceId', v_bill, 'allocationAmount', '3000', 'allocationDate', d + 9));
  perform pg_temp.p11_commit_point();   -- anything the allocations left pending
  perform set_config('p11.r1', v_r1::text, true);
  perform set_config('p11.r2', v_r2::text, true);
  perform set_config('p11.pay', v_pay::text, true);
exception when others then
  if sqlerrm like 'FAILED%' then raise; end if;
  raise exception 'FAILED: scenario — Riley''s % was refused: % %', v_step, sqlstate, sqlerrm;
end $$;

-- ============================================================================
-- STEP 4d — postgres: both receipts and the payment posted.
-- ============================================================================
reset role;
do $$
begin
  perform pg_temp.p11_assert_posted('mfin.receipt', current_setting('p11.r1')::uuid, 'the 4,000 receipt');
  perform pg_temp.p11_assert_posted('mfin.receipt', current_setting('p11.r2')::uuid, 'the 2,000 receipt');
  perform pg_temp.p11_assert_posted('mfin.payment', current_setting('p11.pay')::uuid, 'the 3,000 payment');
end $$;

-- ============================================================================
-- STEP 5 — postgres: bank charge 100 (no document function exists for it); the documents really posted.
-- ============================================================================
reset role;
do $$
declare v_org bigint := current_setting('p11.org')::bigint; d date := current_setting('p11.d')::date; v_bad text;
begin
  perform mfin.fn_mfin_write_journal(v_org, current_setting('p11.book')::uuid, d + 10, mfin.fn_mfin_next_journal_number(v_org, 'TST', d + 10),
    'GL', 'TEST_FIXTURE', 'P11 TEST bank charge (rolled back)', jsonb_build_array(
      jsonb_build_object('a', current_setting('p11.exp1')::uuid, 'd', 'P11 bank charge', 'dr', 100.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
      jsonb_build_object('a', current_setting('p11.bank')::uuid, 'd', 'P11 bank charge', 'dr', 0, 'cr', 100.00, 'c', null, 'v', null, 'p', null)),
    current_setting('p11.riley')::uuid, false);
  select string_agg(x, '; ') into v_bad from (
    select 'invoice ' || status_code || coalesce(' outstanding ' || outstanding_txn_amount, '') x from mfin.ar_invoice
      where id = current_setting('p11.inv')::uuid and (status_code <> 'POSTED' or posted_journal_entry_id is null or outstanding_txn_amount <> 4000)
    union all
    select 'bill ' || status_code || coalesce(' outstanding ' || outstanding_txn_amount, '') from mfin.ap_invoice
      where id = current_setting('p11.bill')::uuid and (status_code <> 'POSTED' or posted_journal_entry_id is null or outstanding_txn_amount <> 4000)) z;
  if v_bad is not null then raise exception 'FAILED: scenario — the documents did not post as expected: %.', v_bad; end if;
end $$;

-- ============================================================================
-- STEP 6 — Riley: every report AFTER; CHECKS 1, 2, 3, 4, 8, 7 (so far).
-- ============================================================================
select pg_temp.p11_as(current_setting('p11.riley'));
set local role authenticated;
do $$
declare
  b jsonb := current_setting('p11.before')::jsonb; a jsonb; v_tb jsonb; v_pos numeric; v_neg numeric;
  v_bank numeric; v_ar numeric; v_ap numeric; v_ta numeric; v_tl numeric; v_te numeric;
  v_rev numeric; v_exp numeric; v_net numeric; v_due date; v_bucket text; v_ar_row numeric; v_ap_row numeric;
  v_pm_rev numeric; v_pm_cost numeric; v_pm_margin numeric; v_abs_a numeric; v_abs_l numeric; v_abs_e numeric; v_uncl numeric;
  v_rep jsonb := current_setting('p11.report')::jsonb; v_o jsonb;
begin
  a := pg_temp.p11_reports(current_setting('p11.book_code'));
  perform set_config('p11.after', a::text, true);

  -- CHECK 1 — trial balance.
  v_tb := pg_temp.p11_tb_delta(pg_temp.p11_tb(b->'tb'), pg_temp.p11_tb(a->'tb'));
  select coalesce(sum(v::numeric) filter (where v::numeric > 0), 0), coalesce(sum(v::numeric) filter (where v::numeric < 0), 0)
    into v_pos, v_neg from jsonb_each_text(v_tb) e(k, v);
  if v_pos <> 34000 or v_neg <> -34000 then
    raise exception 'FAILED: check 1 — trial balance moved +% debit / % credit, expected +34,000 / -34,000. Per account: %.', v_pos, v_neg, v_tb;
  end if;
  if pg_temp.p11_cell(a->'tb', 'total', 'debit') <> pg_temp.p11_cell(a->'tb', 'total', 'credit') then
    raise exception 'FAILED: check 1 — the trial balance does not balance: debit % credit %.',
      pg_temp.p11_cell(a->'tb', 'total', 'debit'), pg_temp.p11_cell(a->'tb', 'total', 'credit');
  end if;

  -- CHECK 2 — balance sheet.
  v_bank := pg_temp.p11_cell(a->'bs', current_setting('p11.bank'), 'amount') - pg_temp.p11_cell(b->'bs', current_setting('p11.bank'), 'amount');
  v_ar := pg_temp.p11_cell(a->'bs', current_setting('p11.ar_acct'), 'amount') - pg_temp.p11_cell(b->'bs', current_setting('p11.ar_acct'), 'amount');
  v_ap := pg_temp.p11_cell(a->'bs', current_setting('p11.ap_acct'), 'amount') - pg_temp.p11_cell(b->'bs', current_setting('p11.ap_acct'), 'amount');
  v_ta := pg_temp.p11_cell(a->'bs', 't-ASSET', 'amount') - pg_temp.p11_cell(b->'bs', 't-ASSET', 'amount');
  v_tl := pg_temp.p11_cell(a->'bs', 't-LIABILITY', 'amount') - pg_temp.p11_cell(b->'bs', 't-LIABILITY', 'amount');
  v_te := pg_temp.p11_cell(a->'bs', 't-EQUITY', 'amount') - pg_temp.p11_cell(b->'bs', 't-EQUITY', 'amount');
  if v_bank <> 22900 or v_ar <> 4000 or v_ap <> 4000 or v_ta <> 26900 or v_tl <> 4000 or v_te <> 22900 then
    raise exception 'FAILED: check 2 — balance sheet moved bank %, AR %, AP %, assets %, liabilities %, equity % (expected 22,900 / 4,000 / 4,000 / 26,900 / 4,000 / 22,900).',
      v_bank, v_ar, v_ap, v_ta, v_tl, v_te;
  end if;
  v_abs_a := pg_temp.p11_cell(a->'bs', 't-ASSET', 'amount'); v_abs_l := pg_temp.p11_cell(a->'bs', 't-LIABILITY', 'amount');
  v_abs_e := pg_temp.p11_cell(a->'bs', 't-EQUITY', 'amount'); v_uncl := pg_temp.p11_cell(a->'bs', 'unclassified', 'amount');
  if v_abs_a <> v_abs_l + v_abs_e then
    raise exception 'FAILED: check 2 — on the whole book assets % <> liabilities % + equity % (unclassified accounts: %).', v_abs_a, v_abs_l, v_abs_e, v_uncl;
  end if;

  -- CHECK 3 — income statement.
  v_rev := pg_temp.p11_cell(a->'is', 't-REVENUE', 'amount') - pg_temp.p11_cell(b->'is', 't-REVENUE', 'amount');
  v_exp := (pg_temp.p11_cell(a->'is', 't-COST', 'amount') + pg_temp.p11_cell(a->'is', 't-EXPENSE', 'amount'))
         - (pg_temp.p11_cell(b->'is', 't-COST', 'amount') + pg_temp.p11_cell(b->'is', 't-EXPENSE', 'amount'));
  v_net := pg_temp.p11_cell(a->'is', 'net', 'amount') - pg_temp.p11_cell(b->'is', 'net', 'amount');
  if v_rev <> 10000 or v_exp <> 7100 or v_net <> 2900 then
    raise exception 'FAILED: check 3 — income statement moved revenue %, expenses %, net % (expected 10,000 / 7,100 / 2,900).', v_rev, v_exp, v_net;
  end if;

  -- CHECK 4 — ageing: the fresh parties' rows (new, so their whole row is the delta).
  v_due := current_setting('p11.d')::date + 2 + current_setting('p11.term_days')::int;
  v_bucket := case when current_setting('p11.as_of')::date - v_due <= 0 then 'current'
                   when current_setting('p11.as_of')::date - v_due <= 30 then 'd1_30'
                   when current_setting('p11.as_of')::date - v_due <= 60 then 'd31_60'
                   when current_setting('p11.as_of')::date - v_due <= 90 then 'd61_90' else 'd90p' end;
  v_ar_row := pg_temp.p11_cell(a->'ar', current_setting('p11.cust'), 'total');
  v_ap_row := pg_temp.p11_cell(a->'ap', current_setting('p11.vend'), 'total');
  if v_ar_row <> 4000 or pg_temp.p11_cell(a->'ar', current_setting('p11.cust'), v_bucket) <> 4000 then
    raise exception 'FAILED: check 4 — AR ageing shows the customer at % total, % in %, expected 4,000 in %.',
      v_ar_row, pg_temp.p11_cell(a->'ar', current_setting('p11.cust'), v_bucket), v_bucket, v_bucket;
  end if;
  if v_ap_row <> 4000 then raise exception 'FAILED: check 4 — AP ageing shows the vendor at %, expected 4,000.', v_ap_row; end if;
  if pg_temp.p11_cell(a->'ar', 'total', 'total') - pg_temp.p11_cell(b->'ar', 'total', 'total') <> 4000
     or pg_temp.p11_cell(a->'ap', 'total', 'total') - pg_temp.p11_cell(b->'ap', 'total', 'total') <> 4000 then
    raise exception 'FAILED: check 4 — the ageing Total rows did not move by 4,000 (AR %, AP %).',
      pg_temp.p11_cell(a->'ar', 'total', 'total') - pg_temp.p11_cell(b->'ar', 'total', 'total'),
      pg_temp.p11_cell(a->'ap', 'total', 'total') - pg_temp.p11_cell(b->'ap', 'total', 'total');
  end if;

  -- CHECK 8 — project margin (the fresh project only carries this test's lines).
  v_pm_rev := pg_temp.p11_cell(a->'pm', current_setting('p11.proj'), 'revenue');
  v_pm_cost := pg_temp.p11_cell(a->'pm', current_setting('p11.proj'), 'cost');
  v_pm_margin := pg_temp.p11_cell(a->'pm', current_setting('p11.proj'), 'margin');
  if v_pm_rev <> 10000 or v_pm_cost <> 7000 or v_pm_margin <> 3000 then
    raise exception 'FAILED: check 8 — project margin shows revenue %, cost %, margin % (expected 10,000 / 7,000 / 3,000; the bank charge carries no project).',
      v_pm_rev, v_pm_cost, v_pm_margin;
  end if;

  -- CHECK 7 — the other book is untouched (re-checked after the credit note).
  if current_setting('p11.other_book') <> '' then
    v_o := pg_temp.p11_reports(current_setting('p11.other_book'));
    if pg_temp.p11_tb(v_o->'tb') <> pg_temp.p11_tb(current_setting('p11.other_before')::jsonb->'tb')
       or pg_temp.p11_cell(v_o->'is', 'net', 'amount') <> pg_temp.p11_cell(current_setting('p11.other_before')::jsonb->'is', 'net', 'amount')
       or pg_temp.p11_cell(v_o->'ar', 'total', 'total') <> pg_temp.p11_cell(current_setting('p11.other_before')::jsonb->'ar', 'total', 'total') then
      raise exception 'FAILED: check 7 — book % (the other Zappos legal entity) changed after postings to book %.', current_setting('p11.other_book'), current_setting('p11.book_code');
    end if;
  end if;

  perform set_config('p11.tb_delta', v_tb::text, true);
  perform set_config('p11.report', (v_rep || jsonb_build_object(
    'check1', jsonb_build_object('debitIncrease', v_pos, 'creditIncrease', -v_neg, 'perAccount', v_tb,
                                 'balances', pg_temp.p11_cell(a->'tb', 'total', 'debit') = pg_temp.p11_cell(a->'tb', 'total', 'credit')),
    'check2', jsonb_build_object('bank', v_bank, 'ar', v_ar, 'ap', v_ap, 'assets', v_ta, 'liabilities', v_tl, 'equityInclProfit', v_te,
                                 'wholeBook', jsonb_build_object('assets', v_abs_a, 'liabilities', v_abs_l, 'equity', v_abs_e, 'unclassified', v_uncl)),
    'check3', jsonb_build_object('revenue', v_rev, 'expenses', v_exp, 'netIncome', v_net),
    'check4', jsonb_build_object('arCustomer', v_ar_row, 'arBucket', v_bucket, 'dueDate', v_due, 'apVendor', v_ap_row),
    'check8', jsonb_build_object('revenue', v_pm_rev, 'cost', v_pm_cost, 'margin', v_pm_margin)))::text, true);
end $$;

-- ============================================================================
-- STEP 7 — postgres: CHECK 5, every TB delta = the sum of this test's own journal lines on that account.
-- ============================================================================
reset role;
do $$
declare v_lines jsonb; v_tb jsonb := current_setting('p11.tb_delta')::jsonb; v_diff text; v_revcount int;
begin
  select coalesce(jsonb_object_agg(account_id::text, s), '{}'::jsonb) into v_lines from (
    select l.account_id, sum(l.debit_amount - l.credit_amount) s
    from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id and l.status = 'ACTIVE'
    where je.organization_id = current_setting('p11.org')::bigint and je.accounting_book_id = current_setting('p11.book')::uuid
      and je.status = 'ACTIVE' and je.status_code = 'POSTED' and je.journal_date <= current_setting('p11.as_of')::date
      and not exists (select 1 from p11_before_je b where b.id = je.id)
    group by l.account_id having sum(l.debit_amount - l.credit_amount) <> 0) x;
  select string_agg(format('%s: report %s, journal lines %s', k, v_tb->>k, v_lines->>k), '; ') into v_diff
  from (select jsonb_object_keys(v_tb) k union select jsonb_object_keys(v_lines)) ks
  where coalesce((v_tb->>k)::numeric, 0) <> coalesce((v_lines->>k)::numeric, 0);
  if v_diff is not null then raise exception 'FAILED: check 5 — the trial balance does not equal this test''s journal lines: %.', v_diff; end if;
  if coalesce((v_lines->>current_setting('p11.rev'))::numeric, 0) <> -10000 then
    raise exception 'FAILED: check 5 — the revenue account moved by % in the journal lines, expected -10,000 (invoice only; receipts must not touch revenue).',
      v_lines->>current_setting('p11.rev');
  end if;
  select count(*) into v_revcount from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
  where l.account_id = current_setting('p11.rev')::uuid and not exists (select 1 from p11_before_je b where b.id = je.id);
  perform set_config('p11.report', (current_setting('p11.report')::jsonb || jsonb_build_object('check5', jsonb_build_object(
    'accountsCompared', (select count(*) from (select jsonb_object_keys(v_tb) union select jsonb_object_keys(v_lines)) z),
    'revenueLines', v_revcount, 'journalLineSums', v_lines)))::text, true);
end $$;

-- ============================================================================
-- STEP 8a — Riley: the 1,000 credit note, posted right after it is created.
-- ============================================================================
select pg_temp.p11_as(current_setting('p11.riley'));
set local role authenticated;
do $$
declare v_cn uuid; d date := current_setting('p11.d')::date;
begin
  v_cn := mfin.fn_mfin_create_ar_credit_note(
    jsonb_build_object('arInvoiceId', current_setting('p11.inv'), 'creditDate', d + 12, 'reason', 'P11 TEST credit (rolled back)'),
    jsonb_build_array(jsonb_build_object('description', 'P11 TEST credit', 'amount', '1000', 'taxAmount', '0')));
  perform pg_temp.p11_commit_point();   -- the credit note's COMMIT
  perform set_config('p11.cn', v_cn::text, true);
exception when others then
  if sqlerrm like 'FAILED%' then raise; end if;
  raise exception 'FAILED: check 6 — Riley''s credit note was refused: % %', sqlstate, sqlerrm;
end $$;

-- ============================================================================
-- STEP 8b — postgres: the credit note posted.
-- ============================================================================
reset role;
do $$
begin
  perform pg_temp.p11_assert_posted('mfin.ar_credit_note', current_setting('p11.cn')::uuid, 'the 1,000 credit note');
end $$;

-- ============================================================================
-- STEP 8c — Riley: CHECK 6 figures, CHECK 7 again; CHECK 10 (500 unapplied); CHECK 9 (a DRAFT invoice); CHECK 11 (Collections).
-- ============================================================================
select pg_temp.p11_as(current_setting('p11.riley'));
set local role authenticated;
do $$
declare
  a jsonb := current_setting('p11.after')::jsonb; c jsonb; u jsonb; d date := current_setting('p11.d')::date;
  v_ar numeric; v_rev numeric; v_age numeric; v_o jsonb; v_r3 uuid; v_draft uuid; v_draft_cust numeric; v_un numeric; v_tot numeric; v_gl numeric;
  s0 jsonb; s1 jsonb; l1 jsonb;
  v_rep jsonb := current_setting('p11.report')::jsonb;
  v_common jsonb := jsonb_build_object('legalEntityId', current_setting('p11.entity'), 'accountingBookId', current_setting('p11.book'),
                                       'accountingPeriodId', current_setting('p11.period'));
begin
  -- CHECK 6 (the credit note was created and posted in STEP 8a / 8b).
  c := pg_temp.p11_reports(current_setting('p11.book_code'));
  v_ar := pg_temp.p11_cell(c->'bs', current_setting('p11.ar_acct'), 'amount') - pg_temp.p11_cell(a->'bs', current_setting('p11.ar_acct'), 'amount');
  v_rev := pg_temp.p11_cell(c->'is', 't-REVENUE', 'amount') - pg_temp.p11_cell(a->'is', 't-REVENUE', 'amount');
  v_age := pg_temp.p11_cell(c->'ar', current_setting('p11.cust'), 'total') - pg_temp.p11_cell(a->'ar', current_setting('p11.cust'), 'total');
  if v_ar <> -1000 or v_rev <> -1000 or v_age <> -1000 then
    raise exception 'FAILED: check 6 — the credit note moved AR %, revenue %, the customer''s ageing % (expected -1,000 each).', v_ar, v_rev, v_age;
  end if;
  v_rep := v_rep || jsonb_build_object('check6', jsonb_build_object('ar', v_ar, 'revenue', v_rev, 'ageing', v_age));

  -- CHECK 7 — the other book still reports what it did before anything here.
  if current_setting('p11.other_book') <> '' then
    v_o := pg_temp.p11_reports(current_setting('p11.other_book'));
    if pg_temp.p11_tb(v_o->'tb') <> pg_temp.p11_tb(current_setting('p11.other_before')::jsonb->'tb')
       or pg_temp.p11_cell(v_o->'is', 'net', 'amount') <> pg_temp.p11_cell(current_setting('p11.other_before')::jsonb->'is', 'net', 'amount')
       or pg_temp.p11_cell(v_o->'ar', 'total', 'total') <> pg_temp.p11_cell(current_setting('p11.other_before')::jsonb->'ar', 'total', 'total')
       or v_o->'pm'->'rows' <> current_setting('p11.other_before')::jsonb->'pm'->'rows' then
      raise exception 'FAILED: check 7 — book % (the other Zappos legal entity) changed after postings to book %.', current_setting('p11.other_book'), current_setting('p11.book_code');
    end if;
    v_rep := v_rep || jsonb_build_object('check7', jsonb_build_object('otherBook', current_setting('p11.other_book'), 'unchanged', true,
               'mainBookCustomerAbsent', pg_temp.p11_cell(v_o->'ar', current_setting('p11.cust'), 'total') = 0));
  else
    v_rep := jsonb_set(v_rep, '{notRun}', (v_rep->'notRun') || to_jsonb('check 7: no ACTIVE book BT001 under another Zappos legal entity'::text));
  end if;

  -- CHECK 11's baseline: the Collections band before the 500 receipt and the DRAFT.
  s0 := mfin.fn_mfin_collections_summary('{}'::jsonb);

  -- CHECK 10 — a 500 receipt left unapplied: a credit in the Unapplied column, and the ageing moves with the GL.
  v_r3 := mfin.fn_mfin_create_receipt(v_common || jsonb_build_object('customerId', current_setting('p11.cust'), 'receiptDate', d + 13,
            'transactionAmount', '500', 'paymentMethodCode', current_setting('p11.method'), 'bankOrCashAccountId', current_setting('p11.bank')));
  perform pg_temp.p11_commit_point();   -- the receipt's COMMIT (it posts; it is just never applied)
  u := pg_temp.p11_reports(current_setting('p11.book_code'));
  v_un := pg_temp.p11_cell(u->'ar', current_setting('p11.cust'), 'unapplied') - pg_temp.p11_cell(c->'ar', current_setting('p11.cust'), 'unapplied');
  v_age := pg_temp.p11_cell(u->'ar', current_setting('p11.cust'), 'total') - pg_temp.p11_cell(c->'ar', current_setting('p11.cust'), 'total');
  v_tot := pg_temp.p11_cell(u->'ar', 'total', 'total') - pg_temp.p11_cell(c->'ar', 'total', 'total');
  v_gl := pg_temp.p11_cell(u->'bs', current_setting('p11.ar_acct'), 'amount') - pg_temp.p11_cell(c->'bs', current_setting('p11.ar_acct'), 'amount');
  if v_un <> -500 or v_age <> -500 or v_tot <> -500 or v_gl <> -500 then
    raise exception 'FAILED: check 10 — a 500 unapplied receipt moved the customer''s Unapplied %, the customer''s ageing %, the ageing Total row %, the AR control account % (expected -500 each).',
      v_un, v_age, v_tot, v_gl;
  end if;
  v_rep := v_rep || jsonb_build_object('check10', jsonb_build_object('unapplied', v_un, 'customerAgeing', v_age, 'ageingTotal', v_tot,
             'arControlAccount', v_gl, 'caption', u->'ar'->>'caption'));

  -- CHECK 9 — a DRAFT invoice: created and NOT fired (its posting stays pending, as between creation and commit).
  -- ⚠️ Nothing after this may call pg_temp.p11_commit_point(), or it would post.
  v_draft := mfin.fn_mfin_create_ar_invoice(
    v_common || jsonb_build_object('customerId', current_setting('p11.cust'), 'paymentTermId', current_setting('p11.term'),
                                   'invoiceDate', d + 14, 'dueDate', d + 14 + current_setting('p11.term_days')::int),
    jsonb_build_array(jsonb_build_object('description', 'P11 TEST draft probe', 'quantity', '1', 'unitPrice', '777', 'taxAmount', '0',
                                         'projectId', current_setting('p11.proj'), 'revenueAccountId', current_setting('p11.rev'))));
  c := pg_temp.p11_reports(current_setting('p11.book_code'));
  v_draft_cust := pg_temp.p11_cell(c->'ar', current_setting('p11.cust'), 'total') - pg_temp.p11_cell(u->'ar', current_setting('p11.cust'), 'total');
  if v_draft_cust <> 0 or pg_temp.p11_tb(c->'tb') <> pg_temp.p11_tb(u->'tb') then
    raise exception 'FAILED: check 9 — an unposted (DRAFT) 777 invoice moved the customer''s ageing by % (expected 0); the ledger moved: %.',
      v_draft_cust, pg_temp.p11_tb(c->'tb') <> pg_temp.p11_tb(u->'tb');
  end if;
  v_rep := v_rep || jsonb_build_object('check9', jsonb_build_object('draftInAgeing', v_draft_cust, 'ledgerMoved', false));

  -- CHECK 11 — Collections (P12): the DRAFT is neither chased nor counted; the unapplied 500 is reported beside the invoices.
  s1 := mfin.fn_mfin_collections_summary('{}'::jsonb);
  l1 := mfin.fn_mfin_list_collections(jsonb_build_object('partyId', current_setting('p11.cust'), 'pageSize', 200));
  if exists (select 1 from jsonb_array_elements(l1->'rows') r where r->>'invoiceId' = v_draft::text)
     or not exists (select 1 from jsonb_array_elements(l1->'rows') r where r->>'invoiceId' = current_setting('p11.inv')) then
    raise exception 'FAILED: check 11 — the customer''s collections list should hold the posted invoice and not the DRAFT: %.', l1->'rows';
  end if;
  if (s1->>'totalOutstanding')::numeric <> (s0->>'totalOutstanding')::numeric then
    raise exception 'FAILED: check 11 — the Collections band''s totalOutstanding moved by % for a DRAFT invoice (expected 0).',
      (s1->>'totalOutstanding')::numeric - (s0->>'totalOutstanding')::numeric;
  end if;
  if d + 13 <= current_date then
    if (s1->>'unappliedReceipts')::numeric - (s0->>'unappliedReceipts')::numeric <> 500
       or (s1->>'unappliedReceiptCount')::int - (s0->>'unappliedReceiptCount')::int <> 1
       or (s1->>'netOutstanding')::numeric - (s0->>'netOutstanding')::numeric <> -500 then
      raise exception 'FAILED: check 11 — the band moved unappliedReceipts %, count %, netOutstanding % (expected +500, +1, -500).',
        (s1->>'unappliedReceipts')::numeric - (s0->>'unappliedReceipts')::numeric,
        (s1->>'unappliedReceiptCount')::int - (s0->>'unappliedReceiptCount')::int,
        (s1->>'netOutstanding')::numeric - (s0->>'netOutstanding')::numeric;
    end if;
  else
    v_rep := jsonb_set(v_rep, '{notRun}', (v_rep->'notRun') || to_jsonb(format(
      'check 11 (unapplied part): the receipt is dated %s, after today (%s); the band counts receipts dated today or earlier', d + 13, current_date)));
  end if;
  v_rep := v_rep || jsonb_build_object('check11', jsonb_build_object(
    'draftListed', false, 'totalOutstandingDelta', (s1->>'totalOutstanding')::numeric - (s0->>'totalOutstanding')::numeric,
    'unappliedReceiptsDelta', (s1->>'unappliedReceipts')::numeric - (s0->>'unappliedReceipts')::numeric,
    'netOutstandingDelta', (s1->>'netOutstanding')::numeric - (s0->>'netOutstanding')::numeric));
  perform set_config('p11.draft', v_draft::text, true);
  perform set_config('p11.report', v_rep::text, true);
end $$;

-- ============================================================================
-- STEP 9 — postgres: the draft's stored status (check 9 evidence); report; roll back.
-- ============================================================================
reset role;
do $$
begin
  raise exception 'PASSED: P11 ledger to reports (rolled back, nothing saved). REPORT: %', jsonb_pretty(
    jsonb_set(current_setting('p11.report')::jsonb, '{check9,storedStatus}',
      to_jsonb((select status_code || ' / outstanding ' || outstanding_txn_amount || ' / journal ' || coalesce(posted_journal_entry_id::text, 'none')
                from mfin.ar_invoice where id = current_setting('p11.draft')::uuid))));
end $$;

rollback;
