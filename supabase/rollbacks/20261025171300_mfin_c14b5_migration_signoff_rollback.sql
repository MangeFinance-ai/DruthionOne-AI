-- Rollback for mfin_c14b5_01_migration_signoff_PROPOSED.sql
--
-- ⚠️ REFUSES WHILE ANY RUN HAS BEEN COMPLETED OR REOPENED, or a MIGRATION_COMPLETED event exists: removing C14b-5 would drop
-- the completion record from the runs and silently lift a go-live lock. Nothing is changed. (Reopen first and decide.)
-- Removes exactly what C14b-5 added: the lock triggers and their functions, complete / reopen, the completion columns and
-- constraint (status back to IN_PROGRESS only), and the APPROVE grants ledgered as 'C14b5'.
begin;

do $$
begin
  if to_regprocedure('mfin.fn_mfin_migration_complete(jsonb)') is null then raise exception 'C14b-5 rollback refused: C14b-5 does not look applied. Nothing was changed.'; end if;
  if exists (select 1 from mfin.migration_run where status = 'COMPLETED' or reopen_count > 0)
     or exists (select 1 from mfin.audit_event where event_type = 'MIGRATION_COMPLETED') then
    raise exception 'C14b-5 rollback refused: a migration run has been completed or reopened. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.migration_grant_ledger where migration_code not in ('C10', 'C10b', 'C14', 'C14b3', 'C14b5')) then
    raise exception 'C14b-5 rollback refused: the grant ledger has rows from later files. Nothing was changed.';
  end if;
end $$;

drop trigger if exists trg_mfin_0_migration_lock_journal on mfin.journal_entry;
drop trigger if exists trg_mfin_0_migration_lock_ar_invoice on mfin.ar_invoice;
drop trigger if exists trg_mfin_0_migration_lock_ap_invoice on mfin.ap_invoice;
drop function if exists mfin.fn_mfin_guard_migration_lock();
drop function if exists mfin.fn_mfin_migration_book_locked(uuid);
drop function if exists mfin.fn_mfin_migration_complete(jsonb);
drop function if exists mfin.fn_mfin_migration_reopen(jsonb);
alter table mfin.migration_run drop constraint chk_mfin_migration_run_completed, drop constraint migration_run_status_check,
  drop column completed_at, drop column completed_by, drop column completion_note, drop column completion_compare, drop column signed_off_with_differences,
  drop column reopened_at, drop column reopened_by, drop column reopen_reason, drop column reopen_count;
alter table mfin.migration_run add constraint migration_run_status_check check (status in ('IN_PROGRESS'));
delete from admin.role_interface_privilege rip using mfin.migration_grant_ledger g
where g.migration_code = 'C14b5' and rip.role_id = g.role_id and rip.interface_id = g.interface_id and rip.privilege_id = g.privilege_id;
delete from mfin.migration_grant_ledger where migration_code = 'C14b5';

do $$
begin
  if exists (select 1 from pg_trigger where not tgisinternal and tgname like 'trg_mfin_0_migration_lock%')
     or to_regprocedure('mfin.fn_mfin_migration_complete(jsonb)') is not null
     or (select pg_get_constraintdef(oid) from pg_constraint where conname = 'migration_run_status_check') <> 'CHECK ((status = ''IN_PROGRESS''::text))' then
    raise exception 'Rollback incomplete.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
