-- Rollback for 20261007230000_app_user_quarantine.sql: renames the table back and restores its grants from the archive.
begin;

do $pre$ begin
  if to_regclass('admin.app_user_quarantine_20261007') is null then raise exception 'The quarantine table is not present (already dropped?). Restore it from the pre-drop backup. Nothing was changed.'; end if;
  if to_regclass('admin.app_user') is not null then raise exception 'admin.app_user already exists. Nothing was changed.'; end if;
end $pre$;

alter table admin.app_user_quarantine_20261007 rename to app_user;
comment on table admin.app_user is null;

do $acl$
declare a record;
begin
  revoke all on admin.app_user from public, anon, authenticated, service_role;
  for a in select x.grantee, x.privilege
           from app_audit.legacy_object_archive r, jsonb_to_recordset(r.acl) as x(grantee text, privilege text)
           where r.migration = '20261007230000' and r.kind = 'table_acl' loop
    if a.grantee = 'public' then execute format('grant %s on admin.app_user to public', a.privilege);
    else execute format('grant %s on admin.app_user to %s', a.privilege, a.grantee); end if;
  end loop;
  delete from app_audit.legacy_object_archive where migration = '20261007230000';
end $acl$;

commit;
notify pgrst, 'reload schema';
