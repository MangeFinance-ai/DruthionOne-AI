-- Rollback for supabase/migrations/20260906160000_add_org_module_interface_media.sql
--
-- Plain SQL script, not a migration -- Supabase does not auto-run it. Run
-- manually (SQL editor or `psql -f`) only if you need to undo that migration.

begin;

-- Restore the branding-assets policy to the bucket list it had before this
-- migration (from 20260904120000_add_impersonation_and_privilege_matrix.sql).
drop policy if exists "authenticated can manage druthion branding assets" on storage.objects;
create policy "authenticated can manage druthion branding assets"
  on storage.objects
  for all
  to authenticated
  using (bucket_id in ('application-logos', 'application-watermarks', 'country-flags'))
  with check (bucket_id in ('application-logos', 'application-watermarks', 'country-flags'));

delete from storage.buckets where id in ('organization-logos', 'application-module-icons', 'application-interface-icons');

comment on column admin.application_interface.icon_path is null;
comment on column admin.application_module.icon_path is null;
comment on column admin.organization.logo_path is null;

alter table admin.application_interface drop column if exists icon_updated_at;
alter table admin.application_interface drop column if exists icon_path;
alter table admin.application_module drop column if exists icon_updated_at;
alter table admin.application_module drop column if exists icon_path;
alter table admin.organization drop column if exists logo_updated_at;
alter table admin.organization drop column if exists logo_path;

commit;
