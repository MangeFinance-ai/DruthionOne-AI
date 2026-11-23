-- supabase/ats-adoption/rollbacks/20261111092000_bulk_selected_decisions_PROPOSED_rollback.sql
-- Removes the three bulk wrappers, their internal check helper and the ledger row. No data changes: records decided or voided
-- through them stay as the single-record functions left them. Deploy an app build without the selection actions first, or
-- ticked-row actions will report a missing function.

begin;

do $pre$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261111092000') then
    raise exception 'BULK_DECISIONS_ROLLBACK_DRIFT: ledger row 20261111092000 is absent; the file was never applied. Nothing was changed.';
  end if;
end
$pre$;

drop function if exists wfo.fn_review_timesheets(uuid[], text, text);
drop function if exists wfo.fn_decide_leave_requests(uuid[], text, text);
drop function if exists mfin.fn_mfin_void_invoices(jsonb);
drop function if exists admin.fn_bulk_selection_check(uuid[], integer);
delete from supabase_migrations.schema_migrations where version = '20261111092000';

do $post$
begin
  if to_regprocedure('wfo.fn_review_timesheets(uuid[], text, text)') is not null
     or to_regprocedure('wfo.fn_decide_leave_requests(uuid[], text, text)') is not null
     or to_regprocedure('mfin.fn_mfin_void_invoices(jsonb)') is not null
     or to_regprocedure('admin.fn_bulk_selection_check(uuid[], integer)') is not null then
    raise exception 'BULK_DECISIONS_ROLLBACK_DRIFT: a function is still present. Rolling back.';
  end if;
end
$post$;

notify pgrst, 'reload schema';

commit;
