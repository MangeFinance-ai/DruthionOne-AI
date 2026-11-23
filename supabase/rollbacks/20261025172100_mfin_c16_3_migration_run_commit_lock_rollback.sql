-- Rollback for mfin_c16_3_01_migration_run_commit_lock_PROPOSED.sql: restores C14b-5's fn_mfin_guard_migration_lock exactly
-- (md5 41cfc02e2fe07ece7fc9042b192b430f), without the migration-run lock. Changes no data; the triggers are not touched.
-- ⚠️ This brings back the sign-off vs. commit race (C16_DRIFT C2).
begin;

do $$
begin
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_guard_migration_lock()')) is distinct from '19885dc8f99658fa51524c6a638682bb' then
    raise exception 'C16-3 rollback refused: fn_mfin_guard_migration_lock is not the C16-3 body. Nothing was changed.';
  end if;
end $$;

create or replace function mfin.fn_mfin_guard_migration_lock()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare v_book uuid; v_what text;
begin
  if tg_table_name = 'journal_entry' then
    if tg_op = 'INSERT' and new.source_document_type = 'OPENING_BALANCE' then
      v_book := new.accounting_book_id; v_what := 'post opening balances';
    elsif tg_op = 'UPDATE' and old.source_document_type = 'OPENING_BALANCE'
          and new.reversal_journal_entry_id is distinct from old.reversal_journal_entry_id then
      v_book := old.accounting_book_id; v_what := 'reverse the opening journal';
    end if;
  elsif mfin.fn_mfin_import_context() then
    v_book := new.accounting_book_id;
    v_what := case tg_table_name when 'ar_invoice' then 'import opening invoices' else 'import opening bills' end;
  end if;
  if v_book is not null and mfin.fn_mfin_migration_book_locked(v_book) then
    raise exception 'The migration of this book is complete, so nobody can % for it. Reopen the migration run (APPROVE on Import, with a reason) first.', v_what
      using errcode = '23514';
  end if;
  return new;
end;
$function$;
revoke all on function mfin.fn_mfin_guard_migration_lock() from public, anon, authenticated;

do $$
begin
  if (select md5(prosrc) from pg_proc where oid = 'mfin.fn_mfin_guard_migration_lock()'::regprocedure) <> '41cfc02e2fe07ece7fc9042b192b430f' then
    raise exception 'C16-3 rollback incomplete: the C14b-5 body was not restored.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
