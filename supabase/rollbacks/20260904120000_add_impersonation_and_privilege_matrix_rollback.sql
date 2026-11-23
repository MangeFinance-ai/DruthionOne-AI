-- Rollback for supabase/migrations/20260904120000_add_impersonation_and_privilege_matrix.sql
--
-- This is a plain SQL script, not a migration -- Supabase does not auto-run it.
-- Run manually (SQL editor or `psql -f`) only if you need to undo the migration.
--
-- Removes only what the migration added. Does not touch privilege rows that may
-- already be referenced by role_interface_privilege grants created after the
-- migration ran (those FKs would block deletion anyway; see note at the bottom).

begin;

-- Functions
drop function if exists admin.fn_end_impersonation_session(uuid, text);
drop function if exists admin.fn_start_impersonation_session(bigint, bigint, text);
drop function if exists admin.fn_impersonation_scope(bigint, bigint, bigint);
drop function if exists admin.fn_effective_interface_privileges(bigint, bigint);

-- Audit table (drops its indexes/policies/constraints along with it)
drop table if exists app_audit.impersonation_audit;

-- Impersonation grant + interface (only if untouched since the migration ran)
delete from admin.role_interface_privilege
where interface_id in (select interface_id from admin.application_interface where interface_code = 'IMPERSONATION')
  and role_id in (select role_id from admin.role where role_code = 'ADMIN');

delete from admin.application_interface where interface_code = 'IMPERSONATION';

-- Storage: branding buckets and their policy
drop policy if exists "authenticated can manage druthion branding assets" on storage.objects;
delete from storage.buckets where id in ('application-logos', 'application-watermarks', 'country-flags');

-- Media/metadata columns
alter table admin.country drop column if exists flag_image_updated_at;
alter table admin.country drop column if exists flag_image_path;
alter table admin.application drop column if exists watermark_updated_at;
alter table admin.application drop column if exists watermark_path;
alter table admin.application drop column if exists logo_updated_at;
alter table admin.application drop column if exists logo_path;

-- Indexes
drop index if exists admin.idx_role_interface_privilege_role_interface;
drop index if exists admin.idx_user_role_user_org_status;

-- Constraints (safe no-ops if the migration skipped them due to pre-existing duplicates)
alter table admin.role_interface_privilege
  drop constraint if exists role_interface_privilege_role_interface_privilege_key;
alter table admin.privilege
  drop constraint if exists privilege_privilege_code_key;

comment on table admin.privilege is null;
comment on table admin.role_interface_privilege is null;

-- Privilege rows: only removes the 4 rows this migration inserted, and only if
-- nothing (a role_interface_privilege grant) came to depend on them since.
-- If any of these deletes are blocked by a foreign key, leave that row in place
-- rather than forcing it -- it means the privilege is now in active use.
delete from admin.privilege
where privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
  and not exists (
    select 1 from admin.role_interface_privilege rip where rip.privilege_id = privilege.privilege_id
  );

commit;
