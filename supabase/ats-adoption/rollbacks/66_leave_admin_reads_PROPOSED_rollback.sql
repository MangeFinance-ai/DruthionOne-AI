-- ROLLBACK for file 66 (leave_admin_reads, ledger 20261112278000). PROPOSED, NOT APPLIED. Drops the two read functions and the ledger row. Deploy the app version without Leave Administration's new tabs first, or those tabs show an error.
begin;
do $preflight$ begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112278000') then raise exception 'LADM_ROLLBACK_DRIFT: ledger row 20261112278000 is not there; file 66 is not applied. Nothing was changed.'; end if;
end $preflight$;
drop function wfo.fn_leave_admin_balances(integer, uuid, uuid, text);
drop function wfo.fn_leave_admin_adjustments(integer, uuid, uuid, uuid, integer, integer);
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261112278000';
commit;
