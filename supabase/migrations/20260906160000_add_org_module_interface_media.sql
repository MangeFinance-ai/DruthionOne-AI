-- Druthion One / MFIN
-- Adds a logo to organization and an icon to application_module /
-- application_interface, mirroring the existing application.logo_path /
-- country.flag_image_path pattern exactly (Storage object path + updated_at
-- timestamp, resolved to a public CDN URL at read time -- never a URL or
-- binary blob stored directly).
--
-- Schema: admin. Extends the branding-buckets storage policy created
-- in 20260904120000_add_impersonation_and_privilege_matrix.sql rather than
-- creating a parallel policy, since these are the same kind of asset
-- (non-sensitive, public-read branding/UI imagery) as the buckets already
-- covered by it.
--
-- Idempotent: every statement guards itself (add column if not exists,
-- insert ... where not exists, drop/create policy). Reversible: see
-- supabase/rollbacks/20260906160000_add_org_module_interface_media_rollback.sql
--
-- IMPORTANT -- not executed against the live project (same constraint as the
-- prior two migrations in this project: no service-role key, DB password, or
-- Supabase CLI session available to the assistant that wrote it). Apply only
-- in the confirmed admin environment.

begin;

alter table admin.organization add column if not exists logo_path text;
alter table admin.organization add column if not exists logo_updated_at timestamptz;

alter table admin.application_module add column if not exists icon_path text;
alter table admin.application_module add column if not exists icon_updated_at timestamptz;

alter table admin.application_interface add column if not exists icon_path text;
alter table admin.application_interface add column if not exists icon_updated_at timestamptz;

comment on column admin.organization.logo_path is 'Supabase Storage object path in the organization-logos bucket (not a URL, not binary data).';
comment on column admin.application_module.icon_path is 'Supabase Storage object path in the application-module-icons bucket (not a URL, not binary data).';
comment on column admin.application_interface.icon_path is 'Supabase Storage object path in the application-interface-icons bucket (not a URL, not binary data).';

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
select b.id, b.id, true, 5242880, array['image/png', 'image/jpeg', 'image/webp', 'image/svg+xml']
from (values ('organization-logos'), ('application-module-icons'), ('application-interface-icons')) as b(id)
where not exists (select 1 from storage.buckets where id = b.id);

drop policy if exists "authenticated can manage druthion branding assets" on storage.objects;
create policy "authenticated can manage druthion branding assets"
  on storage.objects
  for all
  to authenticated
  using (bucket_id in ('application-logos', 'application-watermarks', 'country-flags', 'organization-logos', 'application-module-icons', 'application-interface-icons'))
  with check (bucket_id in ('application-logos', 'application-watermarks', 'country-flags', 'organization-logos', 'application-module-icons', 'application-interface-icons'));

commit;
