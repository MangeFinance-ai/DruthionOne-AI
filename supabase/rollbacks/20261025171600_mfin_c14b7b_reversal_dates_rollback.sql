-- Rollback for mfin_c14b7b_01_reversal_dates_PROPOSED.sql
-- Restores the four functions byte for byte to production's pre-C14b-7b bodies (each md5-checked). Changes no data.
-- Roll this back BEFORE C14b-7a (whose rollback refuses while these functions read posting_date).
begin;

create or replace function pg_temp.c14b7_rewrite(p_fn regprocedure, p_md5 text, p_subs jsonb, p_label text)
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
begin
  if not exists (select 1 from pg_proc p where p.pronamespace = 'mfin'::regnamespace and p.proname in ('fn_mfin_void_ar_invoice', 'fn_mfin_void_ap_invoice',
                 'fn_mfin_create_ar_credit_note', 'fn_mfin_create_ap_credit_note') and p.prosrc like '%i.posting_date%') then
    raise exception 'C14b-7b rollback refused: C14b-7b does not look applied. Nothing was changed.';
  end if;
end $$;

do $$
declare v text;
begin
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_void_ar_invoice(jsonb)'::regprocedure, '9d86bc0ca53e5779932f4fe6afb62192', jsonb_build_array(
    jsonb_build_object('old', 'if v_date < i.posting_date then', 'new', 'if v_date < i.invoice_date then', 'count', 1),
    jsonb_build_object('old', '''The void date % is before the invoice''''s posting date %.'', v_date, i.posting_date', 'new', '''The void date % is before the invoice date %.'', v_date, i.invoice_date', 'count', 1)), 'C14b-7b rollback');
  if v <> '87bb22ef1be330d0142e1f7da9713a7b' then raise exception 'C14b-7b rollback: fn_mfin_void_ar_invoice came out as %, not the expected body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_void_ap_invoice(jsonb)'::regprocedure, 'f71dd663becc017f1c2dc37e1c04be4b', jsonb_build_array(
    jsonb_build_object('old', 'if v_date < i.posting_date then', 'new', 'if v_date < i.invoice_date then', 'count', 1),
    jsonb_build_object('old', '''The void date % is before the bill''''s posting date %.'', v_date, i.posting_date', 'new', '''The void date % is before the bill date %.'', v_date, i.invoice_date', 'count', 1)), 'C14b-7b rollback');
  if v <> '9ff00b3a0383d43671fb21260642bbf5' then raise exception 'C14b-7b rollback: fn_mfin_void_ap_invoice came out as %, not the expected body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_create_ar_credit_note(jsonb,jsonb)'::regprocedure, '975983f3223b954322ef60129050896a', jsonb_build_array(
    jsonb_build_object('old', 'if v_date < i.posting_date then', 'new', 'if v_date < i.invoice_date then', 'count', 1),
    jsonb_build_object('old', '''The credit date % is before the invoice''''s posting date %.'', v_date, i.posting_date', 'new', '''The credit date % is before the invoice date %.'', v_date, i.invoice_date', 'count', 1)), 'C14b-7b rollback');
  if v <> '7ccee1c861a00a43c7a09c0d6e3fb3d8' then raise exception 'C14b-7b rollback: fn_mfin_create_ar_credit_note came out as %, not the expected body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_create_ap_credit_note(jsonb,jsonb)'::regprocedure, '46e5a608b71715c161cde492fdfdec5c', jsonb_build_array(
    jsonb_build_object('old', 'if v_date < i.posting_date then', 'new', 'if v_date < i.invoice_date then', 'count', 1),
    jsonb_build_object('old', '''The credit date % is before the bill''''s posting date %.'', v_date, i.posting_date', 'new', '''The credit date % is before the bill date %.'', v_date, i.invoice_date', 'count', 1)), 'C14b-7b rollback');
  if v <> 'cb8138c2a791f84b35356f5580ec6400' then raise exception 'C14b-7b rollback: fn_mfin_create_ap_credit_note came out as %, not the expected body.', v; end if;
end $$;

drop function pg_temp.c14b7_rewrite(regprocedure, text, jsonb, text);
notify pgrst, 'reload schema';

commit;
