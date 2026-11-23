-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK of 20260930236000_mfin_go_live
-- ═══════════════════════════════════════════════════════════════════════════════
-- · Import is put back exactly as it was (saved in mfin.go_live_backup): no more
--   open-ar / open-ap.
-- · The close/reopen, manual journal and opening-balance RPCs and the period and
--   journal guards are dropped. Periods keep whatever status they have.
-- · NOTHING POSTED IS REMOVED: manual, opening and reversal journals, 3900
--   Opening Balance Equity and invoices/bills created from open items are
--   ordinary ledger data. The period audit trail is kept if it has rows.
-- ⚠️ Roll back 20260930236000 BEFORE 20260930235000.
-- ═══════════════════════════════════════════════════════════════════════════════
begin;
do $r239$ begin
  -- 20260930239000 renames the create RPCs and wraps them; undo it first.
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)') is not null then
    raise exception 'ROLLBACK REFUSED: roll back 20260930239000 first.';
  end if;
end $r239$;

do $pre$ begin
  if current_user <> 'postgres' then raise exception 'ROLLBACK R0 REFUSED: run as postgres, not %.', current_user; end if;
  if to_regclass('mfin.go_live_backup') is null then
    raise exception 'ROLLBACK R1 REFUSED: no mfin.go_live_backup — 20260930236000 does not look applied. Nothing was changed.';
  end if;
end $pre$;

do $restore$
declare r record;
begin
  for r in select * from mfin.go_live_backup loop execute r.definition; end loop;
end $restore$;

drop trigger if exists trg_mfin_guard_period_status on mfin.accounting_period;
drop trigger if exists trg_mfin_guard_journal_period on mfin.journal_entry;
drop function if exists mfin.fn_mfin_opening_balance_status(jsonb);
drop function if exists mfin.fn_mfin_post_opening_balances(jsonb);
drop function if exists mfin.fn_mfin_ensure_fiscal_years_from(uuid, date, uuid);
drop function if exists mfin.fn_mfin_ensure_opening_equity_account(uuid, uuid);
drop function if exists mfin.fn_mfin_reverse_journal_entry(jsonb);
drop function if exists mfin.fn_mfin_create_manual_journal(jsonb, jsonb);
drop function if exists mfin.fn_mfin_next_journal_number(bigint, text, date);
drop function if exists mfin.fn_mfin_write_journal(bigint, uuid, date, text, text, text, text, jsonb, uuid);
drop function if exists mfin.fn_mfin_reopen_period(jsonb);
drop function if exists mfin.fn_mfin_close_period(jsonb);
drop function if exists mfin.fn_mfin_period_of_org(uuid);
drop function if exists mfin.fn_mfin_guard_journal_period();
drop function if exists mfin.fn_mfin_guard_period_status();

do $rest$
begin
  if exists (select 1 from mfin.import_job where entity_code in ('open-ar','open-ap')) then
    raise notice 'ROLLBACK NOTE: open-item import jobs exist; import_job keeps the wider entity check as history.';
  else
    alter table mfin.import_job drop constraint if exists import_job_entity_code_check;
    alter table mfin.import_job add constraint import_job_entity_code_check
      check (entity_code in ('customer','vendor','project','account'));
  end if;
  if exists (select 1 from mfin.period_status_event) then
    raise notice 'ROLLBACK NOTE: % period close/reopen event(s) kept as history.', (select count(*) from mfin.period_status_event);
  else
    drop table mfin.period_status_event;
  end if;
end $rest$;

drop table mfin.go_live_backup;

do $post$ begin
  if to_regprocedure('mfin.fn_mfin_close_period(jsonb)') is not null then raise exception 'ROLLBACK POST FAILED.'; end if;
  if (select count(*) from mfin.fn_mfin_import_field_spec('open-ar')) <> 0 then raise exception 'ROLLBACK POST FAILED: import still takes open-ar.'; end if;
  raise notice 'ROLLBACK COMPLETE.';
end $post$;
commit;
