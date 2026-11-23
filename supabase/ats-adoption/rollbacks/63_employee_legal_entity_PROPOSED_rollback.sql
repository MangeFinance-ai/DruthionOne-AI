-- ROLLBACK for file 63 (ledger 20261112275000). PROPOSED, NOT APPLIED. Drops the two functions. It touches no data: the entities already assigned stay assigned (they are data on wfo_employee, owned by file 41).
begin;
do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112275000') then
    raise exception 'EMPENT_ROLLBACK_DRIFT: ledger row 20261112275000 is not there; file 63 is not applied. Nothing was changed.';
  end if;
end $preflight$;
drop function wfo.fn_set_employee_legal_entity(uuid, uuid);
drop function wfo.fn_org_legal_entities(bigint);
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261112275000';
commit;
