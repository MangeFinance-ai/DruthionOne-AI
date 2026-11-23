-- Rollback for mfin_p11c_ageing_posted_and_unapplied_PROPOSED.sql: restores mfin.fn_mfin_run_report byte for byte —
-- the substitutions undone in reverse order, md5-checked from 3c8be2e0ee1696e8e5e3fa81d942e4ae back to 8701a512b87cda0a27ff06916c97ddf5 (C16-2's body). Changes no data.
-- ⚠️ PROPOSED. Uday runs it in the Supabase SQL Editor only if P11c must be undone.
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

do $$
declare v text;
begin
  v := pg_temp.p11c_rewrite('mfin.fn_mfin_run_report(text,jsonb)'::regprocedure, '3c8be2e0ee1696e8e5e3fa81d942e4ae', jsonb_build_array(
    jsonb_build_object('old', regexp_replace($s$· days past due date'
                        || case when exists (select 1 from jsonb_array_elements(v_rows) e where e->>'key' <> 'total'
                                             and coalesce((e->'cells'->>'unapplied')::numeric, 0) <> 0)
                                then ' · unapplied receipts/payments shown as credits' else '' end,$s$, E'\r?\n', E'\r\n', 'g'),
                       'new', $s$· days past due date',$s$, 'count', 1),
    jsonb_build_object('old', $s$'d90p', round(coalesce(sum(b.d4), 0), 2), 'unapplied', round(coalesce(sum(b.unapp), 0), 2), 'total', round(coalesce(sum(b.tot), 0), 2)$s$,
                       'new', $s$'d90p', round(coalesce(sum(b.d4), 0), 2), 'total', round(coalesce(sum(b.tot), 0), 2)$s$, 'count', 1),
    jsonb_build_object('old', $s$'d90p', round(b.d4, 2), 'unapplied', round(b.unapp, 2), 'total', round(b.tot, 2)$s$,
                       'new', $s$'d90p', round(b.d4, 2), 'total', round(b.tot, 2)$s$, 'count', 1),
    jsonb_build_object('old', regexp_replace($s$sum(case when v_as_of - due_date > 90 then amt else 0 end) d4,
             sum(case when due_date is null then amt else 0 end) unapp,$s$, E'\r?\n', E'\r\n', 'g'),
                       'new', $s$sum(case when v_as_of - due_date > 90 then amt else 0 end) d4,$s$, 'count', 1),
    jsonb_build_object('old', regexp_replace($s$and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0 and i.posting_date <= v_as_of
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
                                             where a.payment_id = py.id and a.status = 'ACTIVE'), 0)),$s$, E'\r?\n', E'\r\n', 'g'),
                       'new', $s$and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0 and i.posting_date <= v_as_of),$s$, 'count', 1),
    jsonb_build_object('old', $s$and i.status_code = 'POSTED' and i.outstanding_txn_amount > 0 and i.posting_date <= v_as_of$s$,
                       'new', $s$and i.outstanding_txn_amount > 0 and i.posting_date <= v_as_of$s$, 'count', 2),
    jsonb_build_object('old', regexp_replace($s$jsonb_build_object('key', 'd90p', 'label', '90+ days', 'align', 'right', 'money', true),
      jsonb_build_object('key', 'unapplied', 'label', 'Unapplied', 'align', 'right', 'money', true),$s$, E'\r?\n', E'\r\n', 'g'),
                       'new', $s$jsonb_build_object('key', 'd90p', 'label', '90+ days', 'align', 'right', 'money', true),$s$, 'count', 1)), 'P11c rollback');
  if v <> '8701a512b87cda0a27ff06916c97ddf5' then raise exception 'P11c rollback: fn_mfin_run_report came back as %, not the pre-P11c body. Nothing was changed.', v; end if;
  raise notice 'P11c rolled back: fn_mfin_run_report is % again.', v;
end $$;

drop function pg_temp.p11c_rewrite(regprocedure, text, jsonb, text);
notify pgrst, 'reload schema';
commit;
