-- Rollback for admin_02_media_bucket_policies_PROPOSED.sql
--
-- Drops the three new storage.objects policies this file added. Does not touch
-- "authenticated can manage druthion branding assets" (never modified by the forward file) or
-- must_change_password_guard (not owned by this file).

begin;

drop policy if exists "organization logos are publicly viewable" on storage.objects;
drop policy if exists "org editor manages own organization logo" on storage.objects;
drop policy if exists "confirmed administrator manages module and interface icons" on storage.objects;

do $$
begin
  if exists (
    select 1 from pg_policies
    where schemaname = 'storage' and tablename = 'objects'
      and policyname = 'must_change_password_guard'
  ) is false and to_regclass('storage.objects') is not null then
    raise warning 'must_change_password_guard is absent from storage.objects after this rollback — that policy is not owned by this file and should not have changed. Investigate before assuming this rollback is complete.';
  end if;
end $$;

commit;
