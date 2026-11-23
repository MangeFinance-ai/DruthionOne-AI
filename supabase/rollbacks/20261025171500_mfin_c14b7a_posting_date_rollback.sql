-- Rollback for mfin_c14b7a_01_posting_date_PROPOSED.sql
-- Restores fn_mfin_post_document, fn_mfin_close_period and fn_mfin_run_report byte for byte (each md5-checked back to
-- production's pre-C14b-7a body), drops the posting-date triggers, the guard function, the checks and the columns.
-- ⚠️ REFUSES while C14b-7b or C14b-7c is applied (they read posting_date), or while any invoice or bill posts on a date
--    other than its own invoice date: dropping the column would lose that date. Nothing is changed then.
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
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_date') then
    raise exception 'C14b-7a rollback refused: C14b-7a does not look applied. Nothing was changed.';
  end if;
  if exists (select 1 from pg_proc p where p.pronamespace = 'mfin'::regnamespace
             and p.proname in ('fn_mfin_void_ar_invoice', 'fn_mfin_void_ap_invoice', 'fn_mfin_create_ar_credit_note', 'fn_mfin_create_ap_credit_note',
                               'fn_mfin_import_run_core', 'fn_mfin_import_stage_core')
             and p.prosrc ~ 'posting_date|import_posting_date') then
    raise exception 'C14b-7a rollback refused: C14b-7b or C14b-7c is applied. Roll them back first. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.ar_invoice where posting_date <> invoice_date) or exists (select 1 from mfin.ap_invoice where posting_date <> invoice_date) then
    raise exception 'C14b-7a rollback refused: % invoice(s) and % bill(s) post on a date other than their own; dropping posting_date would lose it. Nothing was changed.',
      (select count(*) from mfin.ar_invoice where posting_date <> invoice_date), (select count(*) from mfin.ap_invoice where posting_date <> invoice_date);
  end if;
end $$;

do $$
declare v text;
begin
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_post_document(text,uuid)'::regprocedure, 'e63335424cdb2bbd5fe5dc7dc5cc0ae9', jsonb_build_array(
    jsonb_build_object('new', 'select i.organization_id, i.legal_entity_id, i.accounting_book_id, i.accounting_period_id, i.invoice_date,',
                       'old', 'select i.organization_id, i.legal_entity_id, i.accounting_book_id, i.accounting_period_id, i.posting_date,', 'count', 2)), 'C14b-7a rollback');
  if v <> '2a8bad7f0568892e189a1ec7ad8a18f6' then raise exception 'C14b-7a rollback: fn_mfin_post_document came back as %, not production''s body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_close_period(jsonb)'::regprocedure, '8977a41a4b899f4245f2a5153a146cc5', jsonb_build_array(
    jsonb_build_object('new', 'and i.invoice_date between p.start_date and p.end_date)',
                       'old', 'and i.posting_date between p.start_date and p.end_date)', 'count', 2)), 'C14b-7a rollback');
  if v <> '78bdc1cffb6566198b51066d4f8a9fe0' then raise exception 'C14b-7a rollback: fn_mfin_close_period came back as %, not production''s body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_run_report(text,jsonb)'::regprocedure, 'c06d4622b0335be9f7fabf8a2393c756', jsonb_build_array(
    jsonb_build_object('new', 'and i.outstanding_txn_amount > 0 and i.invoice_date <= v_as_of',
                       'old', 'and i.outstanding_txn_amount > 0 and i.posting_date <= v_as_of', 'count', 2)), 'C14b-7a rollback');
  if v <> 'a85654a7b47046f8ce1c38910409a644' then raise exception 'C14b-7a rollback: fn_mfin_run_report came back as %, not production''s body.', v; end if;
end $$;

drop trigger if exists trg_mfin_ar_invoice_posting_date on mfin.ar_invoice;
drop trigger if exists trg_mfin_ap_invoice_posting_date on mfin.ap_invoice;
drop function if exists mfin.fn_mfin_guard_posting_date();
alter table mfin.ar_invoice drop constraint chk_mfin_ar_invoice_posting_date, drop column posting_date;
alter table mfin.ap_invoice drop constraint chk_mfin_ap_invoice_posting_date, drop column posting_date;

do $$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name in ('ar_invoice', 'ap_invoice') and column_name = 'posting_date') then
    raise exception 'Rollback incomplete.';
  end if;
end $$;

drop function pg_temp.c14b7_rewrite(regprocedure, text, jsonb, text);
notify pgrst, 'reload schema';

commit;
