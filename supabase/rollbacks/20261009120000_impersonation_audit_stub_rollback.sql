-- Rollback: removes the stub, and only the stub (refuses if the function has since been replaced by a real implementation).
begin;
do $pre$ begin
  if not exists (select 1 from pg_proc where oid = to_regprocedure('admin.fn_impersonation_audit_for_session(uuid)') and prosrc like '%stub -- full implementation deferred%') then raise exception 'ROLLBACK PRECONDITION: the function is missing or is no longer the stub. Nothing was changed.'; end if;
end $pre$;
drop function admin.fn_impersonation_audit_for_session(uuid);
notify pgrst, 'reload schema';
commit;
