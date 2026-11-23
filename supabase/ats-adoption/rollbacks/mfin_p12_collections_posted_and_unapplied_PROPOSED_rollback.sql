-- Rollback for mfin_p12_collections_posted_and_unapplied_PROPOSED.sql: restores fn_mfin_list_collections and
-- fn_mfin_collections_summary byte for byte (the substitutions undone in reverse, md5-checked back to the pre-P12 body in
-- whichever line endings production holds). Changes no data.
-- ⚠️ PROPOSED. Uday runs it in the Supabase SQL Editor only if P12 must be undone.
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

do $$
begin
  perform pg_temp.p12_rewrite('mfin.fn_mfin_list_collections(jsonb)'::regprocedure,
    jsonb_build_object('crlf', jsonb_build_object('before', '7f47244e92224c95083aae42e36a54ed', 'after', 'b20e69c0a5a44c9199fbc09ff2d05313'),
                             'lf',   jsonb_build_object('before', '6a5b6fb6ac692e604082e839f0279a48', 'after', 'bfff20b198908754baaeb8e44dc9ea73')),
    jsonb_build_array(
    jsonb_build_object('old', $s$where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0$s$,
                       'new', $s$where i.organization_id = v_org and i.status = 'ACTIVE' and i.outstanding_txn_amount > 0$s$, 'count', 1)), 'P12 rollback');
  perform pg_temp.p12_rewrite('mfin.fn_mfin_collections_summary(jsonb)'::regprocedure,
    jsonb_build_object('crlf', jsonb_build_object('before', '88c93f6d333befbf9b4c80869dc91fa6', 'after', '608c97a1ce7585a2e973df3ea01bfc7c'),
                             'lf',   jsonb_build_object('before', 'cc5c198e4dcf2b18a2e1ffa59512a567', 'after', 'ca935fd37776d34cf203bed0041e723b')),
    jsonb_build_array(
    jsonb_build_object('old', $s$'invoiceCount', (select count(*) from c),
    'unappliedReceipts', coalesce((select sum(amt) from u), 0),
    'unappliedReceiptCount', (select count(*) from u),
    'netOutstanding', coalesce((select sum(amt) from c), 0) - coalesce((select sum(amt) from u), 0),$s$,
                       'new', $s$'invoiceCount', (select count(*) from c),$s$, 'count', 1),
    jsonb_build_object('old', $s$from mfin.ar_invoice i where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0),
  u as (
    select (rc.transaction_amount - coalesce((select sum(a.allocated_txn_amount) from mfin.receipt_allocation a
                                              where a.receipt_id = rc.id and a.status = 'ACTIVE'), 0)) amt
    from mfin.receipt rc
    where rc.organization_id = v_org and rc.status = 'ACTIVE' and rc.status_code = 'POSTED' and rc.receipt_date <= current_date
      and rc.transaction_amount > coalesce((select sum(a.allocated_txn_amount) from mfin.receipt_allocation a
                                            where a.receipt_id = rc.id and a.status = 'ACTIVE'), 0))$s$,
                       'new', $s$from mfin.ar_invoice i where i.organization_id = v_org and i.status = 'ACTIVE' and i.outstanding_txn_amount > 0)$s$, 'count', 1)), 'P12 rollback');
  raise notice 'P12 rolled back: both Collections functions are their pre-P12 bodies again.';
end $$;

drop function pg_temp.p12_rewrite(regprocedure, jsonb, jsonb, text);
notify pgrst, 'reload schema';
commit;
