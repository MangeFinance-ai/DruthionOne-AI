-- Rollback for mfin_006_01_collections_expenses_book_scope_PROPOSED.sql.
--
-- Restores fn_mfin_list_collections and fn_mfin_collections_summary to P12's
-- "after" bodies — NOT the pre-P12 bodies — since this fix was written to
-- apply strictly after P12 and P12 is not undone by this rollback. Restores
-- fn_mfin_list_expenses to its own original (pre-fix) body, independent of
-- P12.
--
-- ⚠️ This restores the cross-book defect described in the PROPOSED file's
--    header. Only run this if the fix itself needs to be backed out.
--
-- Same in-place-rewrite idiom as the forward file (and P12/C16-2), run in
-- reverse: each substitution's old/new are swapped, and every pin/assertion
-- is checked in both line-ending variants.

begin;
set local lock_timeout = '5s';

create or replace function pg_temp.mfin006_unrewrite(p_fn regprocedure, p_pins jsonb, p_subs jsonb, p_label text)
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
-- Preflight: require MFIN-006's "after" body (CRLF or LF) on all three.
-- ============================================================================
do $preflight$
declare v_lc_md5 text; v_cs_md5 text; v_le_md5 text;
begin
  if to_regprocedure('mfin.fn_mfin_list_collections(jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_collections_summary(jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_list_expenses(jsonb)') is null then
    raise exception 'ROLLBACK PREFLIGHT FAILED: one of the three functions is missing.';
  end if;
  select md5(prosrc) into v_lc_md5 from pg_proc where oid = 'mfin.fn_mfin_list_collections(jsonb)'::regprocedure;
  select md5(prosrc) into v_cs_md5 from pg_proc where oid = 'mfin.fn_mfin_collections_summary(jsonb)'::regprocedure;
  select md5(prosrc) into v_le_md5 from pg_proc where oid = 'mfin.fn_mfin_list_expenses(jsonb)'::regprocedure;
  if v_lc_md5 not in ('bb26adb68b7a9559d590f31aa433654f', '5912372dba5e5f1a594f202a9af52516') then
    raise exception 'ROLLBACK PREFLIGHT DRIFT: fn_mfin_list_collections is %, not MFIN-006''s after body. Nothing was changed.', v_lc_md5;
  end if;
  if v_cs_md5 not in ('e407b630b72341b8026a9439b7ed7f81', '26a5b8d77ddb097028499005836a8df9') then
    raise exception 'ROLLBACK PREFLIGHT DRIFT: fn_mfin_collections_summary is %, not MFIN-006''s after body. Nothing was changed.', v_cs_md5;
  end if;
  if v_le_md5 not in ('bc2dc7461e37f23b165680b94ad54280', 'f2adbc81cb5b9b5a61cd2491c3c38812') then
    raise exception 'ROLLBACK PREFLIGHT DRIFT: fn_mfin_list_expenses is %, not MFIN-006''s after body. Nothing was changed.', v_le_md5;
  end if;
end $preflight$;

-- ============================================================================
-- Restore fn_mfin_list_collections to P12's after body.
-- ============================================================================
do $$
begin
  perform pg_temp.mfin006_unrewrite('mfin.fn_mfin_list_collections(jsonb)'::regprocedure,
    jsonb_build_object('lf',   jsonb_build_object('before', 'bb26adb68b7a9559d590f31aa433654f', 'after', '6a5b6fb6ac692e604082e839f0279a48'),
                        'crlf', jsonb_build_object('before', '5912372dba5e5f1a594f202a9af52516', 'after', '7f47244e92224c95083aae42e36a54ed')),
    jsonb_build_array(
      jsonb_build_object('old', $s$v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_book uuid; v_ccy text;$s$,
                         'new', $s$v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_ccy text;$s$, 'count', 1),
      jsonb_build_object('old', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MI_COLLECTIONS');
  v_book := mfin.fn_mfin_resolve_book(v_org, v_q->>'bookCode');
  if v_book is null then
    return jsonb_build_object('rows', '[]'::jsonb, 'total', 0, 'page', v_page, 'pageSize', v_size, 'currency', null);
  end if;
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = v_book;$s$,
                         'new', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MI_COLLECTIONS');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);$s$, 'count', 1),
      jsonb_build_object('old', $s$where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0$s$,
                         'new', $s$where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0$s$, 'count', 1)
    ), 'MFIN-006 rollback');
end $$;

-- ============================================================================
-- Restore fn_mfin_collections_summary to P12's after body.
-- ============================================================================
do $$
begin
  perform pg_temp.mfin006_unrewrite('mfin.fn_mfin_collections_summary(jsonb)'::regprocedure,
    jsonb_build_object('lf',   jsonb_build_object('before', 'e407b630b72341b8026a9439b7ed7f81', 'after', 'cc5c198e4dcf2b18a2e1ffa59512a567'),
                        'crlf', jsonb_build_object('before', '26a5b8d77ddb097028499005836a8df9', 'after', '88c93f6d333befbf9b4c80869dc91fa6')),
    jsonb_build_array(
      jsonb_build_object('old', $s$declare v_org bigint; v_book uuid; v_ccy text; v_res jsonb;$s$,
                         'new', $s$declare v_org bigint; v_ccy text; v_res jsonb;$s$, 'count', 1),
      jsonb_build_object('old', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MI_COLLECTIONS');
  v_book := mfin.fn_mfin_resolve_book(v_org, p_query->>'bookCode');
  if v_book is null then
    return jsonb_build_object('totalOutstanding', 0, 'overdueAmount', 0, 'invoiceCount', 0, 'unappliedReceipts', 0, 'unappliedReceiptCount', 0, 'netOutstanding', 0, 'currency', null, 'buckets', '[]'::jsonb);
  end if;
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = v_book;$s$,
                         'new', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MI_COLLECTIONS');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);$s$, 'count', 1),
      jsonb_build_object('old', $s$from mfin.ar_invoice i where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0),$s$,
                         'new', $s$from mfin.ar_invoice i where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0),$s$, 'count', 1),
      jsonb_build_object('old', $s$where rc.organization_id = v_org and rc.accounting_book_id = v_book and rc.status = 'ACTIVE' and rc.status_code = 'POSTED' and rc.receipt_date <= current_date$s$,
                         'new', $s$where rc.organization_id = v_org and rc.status = 'ACTIVE' and rc.status_code = 'POSTED' and rc.receipt_date <= current_date$s$, 'count', 1)
    ), 'MFIN-006 rollback');
end $$;

-- ============================================================================
-- Restore fn_mfin_list_expenses to its original (pre-fix) body.
-- ============================================================================
do $$
begin
  perform pg_temp.mfin006_unrewrite('mfin.fn_mfin_list_expenses(jsonb)'::regprocedure,
    jsonb_build_object('lf',   jsonb_build_object('before', 'bc2dc7461e37f23b165680b94ad54280', 'after', '4a9faf767b70d01649f31b802f27db8c'),
                        'crlf', jsonb_build_object('before', 'f2adbc81cb5b9b5a61cd2491c3c38812', 'after', 'ed8e2f0c6df97fc4d4fae842d0af49fe')),
    jsonb_build_array(
      jsonb_build_object('old', $s$v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_book uuid; v_ccy text;$s$,
                         'new', $s$v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_ccy text;$s$, 'count', 1),
      jsonb_build_object('old', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MO_EXPENSE');
  v_book := mfin.fn_mfin_resolve_book(v_org, v_q->>'bookCode');
  if v_book is null then
    return jsonb_build_object('rows', '[]'::jsonb, 'total', 0, 'page', v_page, 'pageSize', v_size, 'currency', null);
  end if;
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = v_book;$s$,
                         'new', $s$  v_org := mfin.fn_mfin_read_org('MFIN_MO_EXPENSE');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);$s$, 'count', 1),
      jsonb_build_object('old', $s$where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE' and i.status_code <> 'VOID'$s$,
                         'new', $s$where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code <> 'VOID'$s$, 'count', 1)
    ), 'MFIN-006 rollback');
end $$;

drop function pg_temp.mfin006_unrewrite(regprocedure, jsonb, jsonb, text);
notify pgrst, 'reload schema';
commit;
