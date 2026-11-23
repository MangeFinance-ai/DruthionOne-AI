-- ROLLBACK for file 64 (leave_country_and_balances, ledger 20261112276000). PROPOSED, NOT APPLIED. Run the rollbacks of files 65 and 66 first (they call the helpers dropped here).
-- Restores the live fn_leave_resolve_request from wfo.c64_backup, drops the two helpers and the backup, removes the ledger row. Refuses if the resolver is not the body file 64 installed, or if a later file still depends on the helpers.
begin;

do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112276000') then
    raise exception 'LCB_ROLLBACK_DRIFT: ledger row 20261112276000 is not there; file 64 is not applied. Nothing was changed.';
  end if;
  if to_regclass('wfo.c64_backup') is null or (select count(*) from wfo.c64_backup) <> 1 then
    raise exception 'LCB_ROLLBACK_DRIFT: the saved definition is missing. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)')) is distinct from '8a50958973ed099b5e86d4634e4e1983' then
    raise exception 'LCB_ROLLBACK_DRIFT: wfo.fn_leave_resolve_request is not the body file 64 installed. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version in ('20261112277000', '20261112278000')) then
    raise exception 'LCB_ROLLBACK_DRIFT: files 65 or 66 are still applied and call the helpers; roll them back first. Nothing was changed.';
  end if;
end $preflight$;

do $restore$
declare v_def text;
begin
  select def into v_def from wfo.c64_backup;
  execute v_def;
end $restore$;
drop function wfo.fn_leave_balance_rows(bigint, integer, uuid, uuid, uuid);
drop function wfo.fn_leave_employee_country(bigint, uuid);
drop table wfo.c64_backup;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112276000';

commit;
