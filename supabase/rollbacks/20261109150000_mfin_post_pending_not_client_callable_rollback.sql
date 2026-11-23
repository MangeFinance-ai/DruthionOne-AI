-- Rollback for 20261109150000_mfin_post_pending_not_client_callable.sql. Roll back E FIRST (E, B, D, C, A).
-- Re-grants EXACTLY what migration E recorded having revoked (PUBLIC / anon / authenticated, with grant option where it had one) and then
-- drops the record. A grant that was not there before E is not created. If the record is missing (E never ran, or this rollback already
-- ran) it does nothing and says so.
begin;

do $r$
declare r record; v_n int := 0;
begin
  if to_regclass('mfin.migration_acl_backup_20261109150000') is null then
    raise notice 'rollback E: no record of revoked grants (migration E was not applied, or it is already rolled back); nothing to re-grant.';
    return;
  end if;
  for r in select function_signature, grantee, is_grantable from mfin.migration_acl_backup_20261109150000 order by 1, 2 loop
    -- The function may have been dropped or re-created since; only re-grant on a function that is still there under that signature.
    if to_regprocedure(r.function_signature) is null then
      raise notice 'rollback E: % no longer exists; its recorded grant to % is skipped.', r.function_signature, r.grantee;
      continue;
    end if;
    if r.grantee <> 'PUBLIC' and not exists (select 1 from pg_roles where rolname = r.grantee) then
      raise notice 'rollback E: role % no longer exists; its recorded grant is skipped.', r.grantee;
      continue;
    end if;
    execute format('grant execute on function %s to %s%s', r.function_signature,
                   case when r.grantee = 'PUBLIC' then 'public' else quote_ident(r.grantee) end,
                   case when r.is_grantable then ' with grant option' else '' end);
    v_n := v_n + 1;
  end loop;
  raise notice 'rollback E: % grant(s) restored.', v_n;
end $r$;

drop table if exists mfin.migration_acl_backup_20261109150000;

notify pgrst, 'reload schema';
commit;
