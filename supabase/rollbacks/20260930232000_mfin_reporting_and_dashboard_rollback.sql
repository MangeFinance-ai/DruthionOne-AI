-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK 20260930232000 — MFIN reporting, dashboard and ledger reads
-- Drops the read RPCs and their helpers. They write nothing, so no data changes.
-- ═══════════════════════════════════════════════════════════════════════════════
begin;
do $r239$ begin
  -- 20260930239000 renames the create RPCs and wraps them; undo it first.
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)') is not null then
    raise exception 'ROLLBACK REFUSED: roll back 20260930239000 first.';
  end if;
end $r239$;
do $rb$
begin
  if current_user <> 'postgres' then
    raise exception 'Run as postgres, not %.', current_user;
  end if;
end $rb$;

drop function if exists mfin.fn_mfin_run_report(text, jsonb);
drop function if exists mfin.fn_mfin_dashboard_summary(jsonb);
drop function if exists mfin.fn_mfin_list_journal_entries(jsonb);
drop function if exists mfin.fn_mfin_get_journal_entry(uuid);
drop function if exists mfin.fn_mfin_journal_entry_json(uuid);
drop function if exists mfin.fn_mfin_list_posting_batches(jsonb);
drop function if exists mfin.fn_mfin_get_posting_batch(uuid);
drop function if exists mfin.fn_mfin_posting_batch_json(uuid);
drop function if exists mfin.fn_mfin_general_ledger(jsonb);
drop function if exists mfin.fn_mfin_list_collections(jsonb);
drop function if exists mfin.fn_mfin_collections_summary(jsonb);
drop function if exists mfin.fn_mfin_list_expenses(jsonb);
drop function if exists mfin.fn_mfin_gl_lines(uuid, date, date);
drop function if exists mfin.fn_mfin_resolve_book(bigint, text);
drop function if exists mfin.fn_mfin_read_org(text);
drop function if exists mfin.fn_mfin_account_class(text);
drop function if exists mfin.fn_mfin_query_date(jsonb, text);
drop function if exists mfin.fn_mfin_aging_bucket(integer);

do $post$
declare v_bad text;
begin
  select string_agg(p.proname, ', ') into v_bad from pg_proc p
  where p.pronamespace = 'mfin'::regnamespace
    and p.proname in ('fn_mfin_run_report','fn_mfin_dashboard_summary','fn_mfin_list_journal_entries','fn_mfin_get_journal_entry',
                      'fn_mfin_journal_entry_json','fn_mfin_list_posting_batches','fn_mfin_get_posting_batch','fn_mfin_posting_batch_json',
                      'fn_mfin_general_ledger','fn_mfin_list_collections','fn_mfin_collections_summary','fn_mfin_list_expenses',
                      'fn_mfin_gl_lines','fn_mfin_resolve_book','fn_mfin_read_org','fn_mfin_account_class','fn_mfin_query_date',
                      'fn_mfin_aging_bucket');
  if v_bad is not null then raise exception 'ROLLBACK FAILED: still present: %', v_bad; end if;
  raise notice 'ROLLBACK 20260930232000 COMPLETE.';
end $post$;
commit;
