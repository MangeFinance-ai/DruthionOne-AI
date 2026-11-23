-- MFIN-006 (FX validation) — scope collections/expenses reads to one accounting book.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_006_01_collections_expenses_book_scope_PROPOSED_rollback.sql
--
-- ============================================================================
-- ⚠️ REQUIRED ORDER: mfin_p12_collections_posted_and_unapplied_PROPOSED.sql FIRST.
-- ============================================================================
-- P12 and this file both redefine fn_mfin_list_collections and
-- fn_mfin_collections_summary starting from the SAME "before" body (both were
-- created by 20260930232000 and never rewritten since). P12 was written first
-- and is the planned order in the P11c/P12 deployment checklist — applying
-- this file first would consume that starting body and permanently block P12
-- (and vice versa is the ordinary, intended sequence). This file's preflight
-- therefore requires P12's "after" body to already be live on both functions
-- and refuses, by name, if it instead finds the original pre-P12 body ("apply
-- P12 first") or anything else ("drift — re-check before applying").
--
-- fn_mfin_list_expenses is untouched by P12 (P12's own header says so), so its
-- preflight is independent: it pins its own current body directly.
--
-- ============================================================================
-- LINE ENDINGS
-- ============================================================================
-- Every function last defined by the 2026-09-30 MFIN batch — which includes
-- 20260930232000 (fn_mfin_list_collections, fn_mfin_collections_summary) and
-- 20260930233000 (fn_mfin_list_expenses) — is stored in production with CRLF
-- line endings; this repository's copies are LF (same text, confirmed by
-- md5 — `supabase/ats-adoption/live-snapshots/C16_DRIFT.md` drift #8, and
-- P12's own header makes the same CRLF/LF split for these two functions).
-- Whether production holds any of these three with CRLF or LF is therefore
-- not assumed: every preflight and every "after" pin below carries BOTH
-- variants, exactly as P12 does, and the one in-place rewrite function below
-- (`pg_temp.mfin006_rewrite`, the same idiom as P12's `p12_rewrite` and
-- C16-2's rewrite) detects which line ending the live body uses and makes
-- every substitution's newlines match it, so the unmodified parts of the body
-- are never touched.
--
-- Every CRLF md5 below was computed from the actual source text (the
-- repository's LF text with `\n` replaced by `\r\n`), run through PGlite, not
-- guessed — see MFIN_006_fx_validation_2026-10-30.md's follow-up section for
-- the exact derivation, which also cross-checked every P12 "before"/"after"
-- md5 pinned here against P12's own file and found them identical.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- mfin.fn_mfin_list_collections, mfin.fn_mfin_collections_summary and
-- mfin.fn_mfin_list_expenses each resolve ONE accounting book purely to label
-- the response:
--
--   select ab.functional_currency_code into v_ccy from mfin.accounting_book ab
--   where ab.id = mfin.fn_mfin_resolve_book(v_org, null);
--
-- `fn_mfin_resolve_book(org, null)` returns the organization's first-created
-- ACTIVE book (see its own body, 20260930232000 lines 90-111) — an arbitrary
-- default, not "the" book. The invoice/bill (and, in the summary, receipt)
-- query that follows is filtered only by `organization_id = v_org`, with no
-- `accounting_book_id` predicate at all. Every other reader in the same files
-- (fn_mfin_dashboard_summary, fn_mfin_run_report's trial-balance/balance-
-- sheet/income-statement/ageing/project-margin branches, fn_mfin_general
-- _ledger) resolves a book via `p_query->>'bookCode'` and filters every row by
-- `accounting_book_id = v_book`. These three did not.
--
-- In an organization with one accounting book this is invisible — the
-- resolved default book IS the only book, so the missing filter never
-- excludes or mislabels anything. The defect only shows once a second book
-- exists (confirmed live today: `mfin.accounting_book` has no uniqueness
-- constraint limiting an organization to one book, and the invoice/receipt
-- write path already supports multiple books per organization — see
-- MFIN_006_fx_validation_2026-10-30.md Part 1 and Part 2's "cross-book
-- collections/expenses" scenario for the PGlite proof). Once a second book
-- exists:
--   - mfin.fn_mfin_collections_summary summed `i.outstanding_txn_amount`
--     (and, after P12, unapplied-receipt amounts) across EVERY book the
--     organization has, in whatever currencies those books report in, into
--     one number — a sum across currencies — and labelled it with the
--     default book's currency, which is wrong for every other book.
--   - mfin.fn_mfin_list_collections and mfin.fn_mfin_list_expenses returned
--     rows from every book in one page and reported ONE `currency` field for
--     the whole response — a mislabelled currency for any row not in the
--     default book.
--
-- This needs no accounting-policy decision: it is the same scoping mistake
-- CLAUDE.md rule 2 and this file's sibling readers already avoid, fixed the
-- same way they already fix it — resolve the requested (or default) book via
-- `bookCode`, exactly like fn_mfin_dashboard_summary/fn_mfin_run_report, and
-- filter every row by it (including the unapplied-receipts CTE P12 added to
-- fn_mfin_collections_summary — a receipt recorded in a different book is in
-- that book's currency too, so it needs the same filter or it reopens the
-- same defect through a different column). Nothing about currency
-- conversion, FX rates, or translation is touched; a multi-book organization
-- simply gets per-book collections/expenses views instead of one meaningless
-- blended one, and a single-book organization's response is unchanged.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
-- ✅ APPLIED to production 2026-10-30 by the owner, after P12. Verified read-only:
--    docs/mfin-playbook/reports/evidence/2026-10-30/p0_deployment_verification_2026-10-30.md.
--    Not yet recorded as a migration (supabase/ats-adoption/migration-record/README.md).
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — requires P12's "after" body (CRLF or LF) on both
--           collections functions, refusing by name with "apply P12 first"
--           if it instead finds the pre-P12 body, or a named drift exception
--           for anything else; pins fn_mfin_list_expenses's own current body
--           (CRLF or LF) independently; checks the book-id columns exist.
--   PART 2  In-place rewrite (pg_temp.mfin006_rewrite, P12/C16-2's idiom):
--           fn_mfin_list_collections — resolve the book via `bookCode`
--           (default: the org's first ACTIVE book, same default as every
--           other reader), return the same empty shape as the other readers
--           when the org has no book yet, filter the invoice CTE by
--           `accounting_book_id = v_book`.
--   PART 3  Same rewrite for fn_mfin_collections_summary, including the
--           unapplied-receipts CTE P12 added.
--   PART 4  Same rewrite for fn_mfin_list_expenses (independent of P12),
--           filtering on `ap_invoice.accounting_book_id`; the `status_code <>
--           'VOID'` exclusion 20260930233000 added is untouched.
--   PART 5  ACL — re-assert EXECUTE is granted to authenticated and
--           service_role only (an in-place rewrite does not change a
--           function's ACL, so this is a no-op confirmation, not a new
--           grant).
--   PART 6  Postcheck.
--
-- Schema: mfin. Idempotent (a second run finds the already-patched body and
-- the preflight's drift check refuses, naming which function and which md5 it
-- found instead). Transactional.

begin;
set local lock_timeout = '5s';

-- Same idiom as P12's `pg_temp.p12_rewrite` and C16-2's rewrite: the live body
-- may be CRLF or LF (both pinned); every substitution's newlines are made to
-- match whichever the live body turns out to use.
create or replace function pg_temp.mfin006_rewrite(p_fn regprocedure, p_pins jsonb, p_subs jsonb, p_label text)
returns text
language plpgsql
as $$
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
do $preflight$
declare
  v_lc_md5 text; v_cs_md5 text; v_le_md5 text; v_missing text;
  v_p12_before_lc text := 'bfff20b198908754baaeb8e44dc9ea73'; v_p12_before_lc_crlf text := 'b20e69c0a5a44c9199fbc09ff2d05313';
  v_p12_after_lc_lf text := '6a5b6fb6ac692e604082e839f0279a48'; v_p12_after_lc_crlf text := '7f47244e92224c95083aae42e36a54ed';
  v_p12_before_cs_lf text := 'ca935fd37776d34cf203bed0041e723b'; v_p12_before_cs_crlf text := '608c97a1ce7585a2e973df3ea01bfc7c';
  v_p12_after_cs_lf text := 'cc5c198e4dcf2b18a2e1ffa59512a567'; v_p12_after_cs_crlf text := '88c93f6d333befbf9b4c80869dc91fa6';
  v_le_before_lf text := '4a9faf767b70d01649f31b802f27db8c'; v_le_before_crlf text := 'ed8e2f0c6df97fc4d4fae842d0af49fe';
begin
  if to_regprocedure('mfin.fn_mfin_list_collections(jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_collections_summary(jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_list_expenses(jsonb)') is null then
    raise exception 'PREFLIGHT FAILED: one of fn_mfin_list_collections/fn_mfin_collections_summary/fn_mfin_list_expenses is missing.';
  end if;

  select md5(prosrc) into v_lc_md5 from pg_proc where oid = 'mfin.fn_mfin_list_collections(jsonb)'::regprocedure;
  select md5(prosrc) into v_cs_md5 from pg_proc where oid = 'mfin.fn_mfin_collections_summary(jsonb)'::regprocedure;
  select md5(prosrc) into v_le_md5 from pg_proc where oid = 'mfin.fn_mfin_list_expenses(jsonb)'::regprocedure;

  if v_lc_md5 in (v_p12_before_lc, v_p12_before_lc_crlf) then
    raise exception 'PREFLIGHT FAILED: fn_mfin_list_collections is still the pre-P12 body (%). Apply mfin_p12_collections_posted_and_unapplied_PROPOSED.sql FIRST — see this file''s required-order note. Nothing was changed.', v_lc_md5;
  elsif v_lc_md5 not in (v_p12_after_lc_lf, v_p12_after_lc_crlf) then
    raise exception 'PREFLIGHT DRIFT: fn_mfin_list_collections is % (expected P12''s after body, % (LF) or % (CRLF)). Nothing was changed.',
      v_lc_md5, v_p12_after_lc_lf, v_p12_after_lc_crlf;
  end if;

  if v_cs_md5 in (v_p12_before_cs_lf, v_p12_before_cs_crlf) then
    raise exception 'PREFLIGHT FAILED: fn_mfin_collections_summary is still the pre-P12 body (%). Apply mfin_p12_collections_posted_and_unapplied_PROPOSED.sql FIRST — see this file''s required-order note. Nothing was changed.', v_cs_md5;
  elsif v_cs_md5 not in (v_p12_after_cs_lf, v_p12_after_cs_crlf) then
    raise exception 'PREFLIGHT DRIFT: fn_mfin_collections_summary is % (expected P12''s after body, % (LF) or % (CRLF)). Nothing was changed.',
      v_cs_md5, v_p12_after_cs_lf, v_p12_after_cs_crlf;
  end if;

  if v_le_md5 not in (v_le_before_lf, v_le_before_crlf) then
    raise exception 'PREFLIGHT DRIFT: fn_mfin_list_expenses is % (expected the unpatched % (LF) or % (CRLF)). Nothing was changed.',
      v_le_md5, v_le_before_lf, v_le_before_crlf;
  end if;

  select string_agg(t || '.' || c, ', ') into v_missing from (values
    ('ar_invoice', 'accounting_book_id'), ('ap_invoice', 'accounting_book_id'), ('receipt', 'accounting_book_id')) x(t, c)
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = x.t and ic.column_name = x.c);
  if v_missing is not null then raise exception 'PREFLIGHT (drift): column(s) missing: %. Nothing was changed.', v_missing; end if;
end $preflight$;

-- ============================================================================
-- PART 2 — fn_mfin_list_collections: book-scoped, on top of P12's body.
-- ============================================================================
do $$
begin
  perform pg_temp.mfin006_rewrite('mfin.fn_mfin_list_collections(jsonb)'::regprocedure,
    jsonb_build_object('lf',   jsonb_build_object('before', '6a5b6fb6ac692e604082e839f0279a48', 'after', 'bb26adb68b7a9559d590f31aa433654f'),
                        'crlf', jsonb_build_object('before', '7f47244e92224c95083aae42e36a54ed', 'after', '5912372dba5e5f1a594f202a9af52516')),
    jsonb_build_array(
      jsonb_build_object('old', $s$v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_ccy text;$s$,
                         'new', $s$v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_book uuid; v_ccy text;$s$, 'count', 1),
      jsonb_build_object('old', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MI_COLLECTIONS');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);$s$,
                         'new', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MI_COLLECTIONS');
  v_book := mfin.fn_mfin_resolve_book(v_org, v_q->>'bookCode');
  if v_book is null then
    return jsonb_build_object('rows', '[]'::jsonb, 'total', 0, 'page', v_page, 'pageSize', v_size, 'currency', null);
  end if;
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = v_book;$s$, 'count', 1),
      jsonb_build_object('old', $s$where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0$s$,
                         'new', $s$where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0$s$, 'count', 1)
    ), 'MFIN-006');
end $$;

-- ============================================================================
-- PART 3 — fn_mfin_collections_summary: book-scoped, on top of P12's body.
-- ============================================================================
do $$
begin
  perform pg_temp.mfin006_rewrite('mfin.fn_mfin_collections_summary(jsonb)'::regprocedure,
    jsonb_build_object('lf',   jsonb_build_object('before', 'cc5c198e4dcf2b18a2e1ffa59512a567', 'after', 'e407b630b72341b8026a9439b7ed7f81'),
                        'crlf', jsonb_build_object('before', '88c93f6d333befbf9b4c80869dc91fa6', 'after', '26a5b8d77ddb097028499005836a8df9')),
    jsonb_build_array(
      jsonb_build_object('old', $s$declare v_org bigint; v_ccy text; v_res jsonb;$s$,
                         'new', $s$declare v_org bigint; v_book uuid; v_ccy text; v_res jsonb;$s$, 'count', 1),
      jsonb_build_object('old', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MI_COLLECTIONS');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);$s$,
                         'new', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MI_COLLECTIONS');
  v_book := mfin.fn_mfin_resolve_book(v_org, p_query->>'bookCode');
  if v_book is null then
    return jsonb_build_object('totalOutstanding', 0, 'overdueAmount', 0, 'invoiceCount', 0, 'unappliedReceipts', 0, 'unappliedReceiptCount', 0, 'netOutstanding', 0, 'currency', null, 'buckets', '[]'::jsonb);
  end if;
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = v_book;$s$, 'count', 1),
      jsonb_build_object('old', $s$from mfin.ar_invoice i where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0),$s$,
                         'new', $s$from mfin.ar_invoice i where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0),$s$, 'count', 1),
      jsonb_build_object('old', $s$where rc.organization_id = v_org and rc.status = 'ACTIVE' and rc.status_code = 'POSTED' and rc.receipt_date <= current_date$s$,
                         'new', $s$where rc.organization_id = v_org and rc.accounting_book_id = v_book and rc.status = 'ACTIVE' and rc.status_code = 'POSTED' and rc.receipt_date <= current_date$s$, 'count', 1)
    ), 'MFIN-006');
end $$;

-- ============================================================================
-- PART 4 — fn_mfin_list_expenses: book-scoped (independent of P12).
-- ============================================================================
do $$
begin
  perform pg_temp.mfin006_rewrite('mfin.fn_mfin_list_expenses(jsonb)'::regprocedure,
    jsonb_build_object('lf',   jsonb_build_object('before', '4a9faf767b70d01649f31b802f27db8c', 'after', 'bc2dc7461e37f23b165680b94ad54280'),
                        'crlf', jsonb_build_object('before', 'ed8e2f0c6df97fc4d4fae842d0af49fe', 'after', 'f2adbc81cb5b9b5a61cd2491c3c38812')),
    jsonb_build_array(
      jsonb_build_object('old', $s$v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_ccy text;$s$,
                         'new', $s$v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_book uuid; v_ccy text;$s$, 'count', 1),
      jsonb_build_object('old', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MO_EXPENSE');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);$s$,
                         'new', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MO_EXPENSE');
  v_book := mfin.fn_mfin_resolve_book(v_org, v_q->>'bookCode');
  if v_book is null then
    return jsonb_build_object('rows', '[]'::jsonb, 'total', 0, 'page', v_page, 'pageSize', v_size, 'currency', null);
  end if;
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = v_book;$s$, 'count', 1),
      jsonb_build_object('old', $s$where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code <> 'VOID'$s$,
                         'new', $s$where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE' and i.status_code <> 'VOID'$s$, 'count', 1)
    ), 'MFIN-006');
end $$;

-- ============================================================================
-- PART 5 — ACL (confirmation, not a new grant; an in-place rewrite preserves it).
-- ============================================================================
do $acl$
declare v_sig text;
begin
  foreach v_sig in array array['mfin.fn_mfin_list_collections(jsonb)', 'mfin.fn_mfin_collections_summary(jsonb)',
      'mfin.fn_mfin_list_expenses(jsonb)'] loop
    execute format('revoke all on function %s from public', v_sig);
    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute format('revoke all on function %s from anon', v_sig);
    end if;
    if exists (select 1 from pg_roles where rolname = 'authenticated') then
      execute format('grant execute on function %s to authenticated', v_sig);
    end if;
    if exists (select 1 from pg_roles where rolname = 'service_role') then
      execute format('grant execute on function %s to service_role', v_sig);
    end if;
  end loop;
end $acl$;

-- ============================================================================
-- PART 6 — Postcheck: every one of the three now filters by accounting_book_id.
-- ============================================================================
do $post$
declare v_bad text; v_fn record;
begin
  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p where p.pronamespace = 'mfin'::regnamespace
    and p.proname in ('fn_mfin_list_collections', 'fn_mfin_collections_summary', 'fn_mfin_list_expenses')
    and position('accounting_book_id = v_book' in p.prosrc) = 0;
  if v_bad is not null then raise exception 'POST FAILED: still unscoped by accounting_book_id: %', v_bad; end if;

  for v_fn in select f.oid, f.prosecdef, f.proconfig from pg_proc f
              where f.oid in ('mfin.fn_mfin_list_collections(jsonb)'::regprocedure, 'mfin.fn_mfin_collections_summary(jsonb)'::regprocedure,
                              'mfin.fn_mfin_list_expenses(jsonb)'::regprocedure) loop
    if not v_fn.prosecdef then raise exception 'POST FAILED: % is no longer SECURITY DEFINER.', v_fn.oid::regprocedure; end if;
    if v_fn.proconfig is null or not exists (select 1 from unnest(v_fn.proconfig) c where c like 'search_path=%') then
      raise exception 'POST FAILED: % lost its fixed search_path.', v_fn.oid::regprocedure;
    end if;
    if not has_function_privilege('authenticated', v_fn.oid, 'EXECUTE') or has_function_privilege('anon', v_fn.oid, 'EXECUTE') then
      raise exception 'POST FAILED: grants wrong on % (authenticated must execute, anon must not).', v_fn.oid::regprocedure;
    end if;
  end loop;
  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

drop function pg_temp.mfin006_rewrite(regprocedure, jsonb, jsonb, text);
notify pgrst, 'reload schema';
commit;
