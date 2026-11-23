-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK 20260930231000 — MFIN general-ledger posting
--
-- Removes the automatic posting triggers and the posting routines, so new
-- documents are stored as before (status_code 'DRAFT', no journal).
--
-- ⚠️ JOURNALS ALREADY POSTED ARE KEPT. They are financial records that other
--    rows point at (posted_journal_entry_id) and that users may have reported
--    on; deleting them is not a schema rollback. Posted documents keep
--    status_code 'POSTED'. The counts are reported below.
--
-- Roll back 20260930232000 first (its reads call nothing here, but order keeps
-- the chain honest).
-- ═══════════════════════════════════════════════════════════════════════════════
begin;
do $r239$ begin
  -- 20260930239000 renames the create RPCs and wraps them; undo it first.
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)') is not null then
    raise exception 'ROLLBACK REFUSED: roll back 20260930239000 first.';
  end if;
end $r239$;
do $rb$
declare v_je int; v_docs int;
begin
  if current_user <> 'postgres' then
    raise exception 'Run as postgres, not %.', current_user;
  end if;
  if to_regprocedure('mfin.fn_mfin_run_report(text,jsonb)') is not null then
    raise exception 'Roll back 20260930232000 (reporting) first.';
  end if;
  select count(*) into v_je from mfin.journal_entry
  where source_document_type in ('AR_INVOICE','AP_INVOICE','AR_RECEIPT','AP_PAYMENT');
  select (select count(*) from mfin.ar_invoice where posted_journal_entry_id is not null)
       + (select count(*) from mfin.ap_invoice where posted_journal_entry_id is not null)
       + (select count(*) from mfin.receipt where posted_journal_entry_id is not null)
       + (select count(*) from mfin.payment where posted_journal_entry_id is not null) into v_docs;
  raise notice 'Keeping % posted journal entr(y/ies) and % posted document(s).', v_je, v_docs;
end $rb$;

drop trigger if exists trg_mfin_post_ar_invoice on mfin.ar_invoice;
drop trigger if exists trg_mfin_post_ap_invoice on mfin.ap_invoice;
drop trigger if exists trg_mfin_post_receipt on mfin.receipt;
drop trigger if exists trg_mfin_post_payment on mfin.payment;
drop function if exists mfin.fn_mfin_post_on_commit();
drop function if exists mfin.fn_mfin_post_pending_documents();
drop function if exists mfin.fn_mfin_post_pending_for_organization(bigint);
drop function if exists mfin.fn_mfin_post_document(text, uuid);
drop function if exists mfin.fn_mfin_account_by_code(uuid, uuid, text);

do $post$
begin
  if exists (select 1 from pg_trigger where tgname like 'trg_mfin_post_%') then
    raise exception 'ROLLBACK FAILED: a posting trigger survives.';
  end if;
  if to_regprocedure('mfin.fn_mfin_post_document(text,uuid)') is not null then
    raise exception 'ROLLBACK FAILED: the posting engine survives.';
  end if;
  raise notice 'ROLLBACK 20260930231000 COMPLETE.';
end $post$;
commit;
