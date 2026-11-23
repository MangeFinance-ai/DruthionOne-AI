-- Rollback for 20261007102000_temporary_test_users_cleanup.sql.
--
-- Application-owned rows are restored exactly from the owner-only archive. Auth
-- credentials, Auth identities, sessions and tokens were intentionally never
-- archived, so the six Auth rows are recreated as banned placeholders. An operator
-- must use the supported password-reset flow before deliberately re-enabling one.
-- No trigger or foreign key is disabled during this rollback.
begin;

do $preflight$
declare v_n integer;
begin
  if to_regclass('app_audit.cutover_deleted_row_archive') is null then
    raise exception 'The cleanup archive is missing; 20261007102000 cannot be rolled back safely.';
  end if;
  select count(*) into v_n from app_audit.cutover_deleted_row_archive
  where migration = '20261007102000' and table_name = 'auth.users'
    and row_data ->> '__cutover_reason' = 'temporary_identity';
  if v_n <> 6 then
    raise exception 'Expected six archived temporary Auth identities, found %.', v_n;
  end if;
  if exists (
    select 1
    from app_audit.cutover_deleted_row_archive a
    join auth.users u on lower(u.email::text) = lower(a.row_data ->> 'email')
    where a.migration = '20261007102000' and a.table_name = 'auth.users'
      and u.id <> (a.row_data ->> 'id')::uuid
  ) then
    raise exception 'A temporary identity email is now owned by a different Auth UUID; rollback stopped.';
  end if;
end $preflight$;

drop trigger if exists trg_block_obsolete_mfinadmin_assignment on admin.user_role;
drop function if exists admin.fn_block_obsolete_mfinadmin_assignment();

-- Restore the obsolete role's functional state before restoring its assignments.
update admin.role ro
set status = (a.row_data ->> 'status')::boolean,
    org_assignable = (a.row_data ->> 'org_assignable')::boolean,
    updated_at = (a.row_data ->> 'updated_at')::timestamptz
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'admin.role:mfinadmin_state'
  and ro.role_id = (a.row_data ->> 'role_id')::bigint;

update admin.role_application ra
set status = (a.row_data ->> 'status')::boolean,
    updated_at = (a.row_data ->> 'updated_at')::timestamptz
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'admin.role_application:mfinadmin_state'
  and ra.role_application_id = (a.row_data ->> 'role_application_id')::uuid;

update admin.organization_role oro
set status = (a.row_data ->> 'status')::boolean,
    updated_at = (a.row_data ->> 'updated_at')::timestamptz
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'admin.organization_role:mfinadmin_state'
  and oro.organization_role_id = (a.row_data ->> 'organization_role_id')::uuid;

-- Delete only the exact MFIN_ADMIN rows inserted by the forward migration.
delete from admin.user_role ur
using app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000'
  and a.table_name = 'admin.user_role:mfin_admin_replacement'
  and ur.user_role_id = (a.row_data ->> 'user_role_id')::bigint
  and ur.auth_user_id = (a.row_data ->> 'auth_user_id')::uuid
  and ur.role_id = (a.row_data ->> 'role_id')::bigint;

-- Recreate non-login Auth parents first. They stay usable only inside this
-- transaction so ordinary validation triggers can restore the child rows.
insert into auth.users (
  id, instance_id, aud, role, email, confirmed_at, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, is_super_admin, created_at, updated_at,
  deleted_at, banned_until, phone, is_sso_user, is_anonymous
)
select (a.row_data ->> 'id')::uuid,
       (a.row_data ->> 'instance_id')::uuid,
       a.row_data ->> 'aud', a.row_data ->> 'role', a.row_data ->> 'email',
       (a.row_data ->> 'confirmed_at')::timestamptz,
       (a.row_data ->> 'email_confirmed_at')::timestamptz,
       coalesce(a.row_data -> 'raw_app_meta_data', '{}'::jsonb),
       coalesce(a.row_data -> 'raw_user_meta_data', '{}'::jsonb),
       (a.row_data ->> 'is_super_admin')::boolean,
       (a.row_data ->> 'created_at')::timestamptz,
       (a.row_data ->> 'updated_at')::timestamptz,
       null, null, a.row_data ->> 'phone',
       coalesce((a.row_data ->> 'is_sso_user')::boolean, false),
       coalesce((a.row_data ->> 'is_anonymous')::boolean, false)
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'auth.users'
  and not exists (select 1 from auth.users u where u.id = (a.row_data ->> 'id')::uuid);

insert into admin.app_user overriding system value
select (jsonb_populate_record(null::admin.app_user, a.row_data - '__cutover_reason')).*
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'admin.app_user'
  and not exists (
    select 1 from admin.app_user x
    where x.user_id = (a.row_data ->> 'user_id')::bigint
       or x.auth_user_id = (a.row_data ->> 'auth_user_id')::uuid);

-- Membership must precede user_role because the normal assignment validator
-- requires an active membership. Context and audit rows then follow.
insert into admin.user_organization
select (jsonb_populate_record(null::admin.user_organization, a.row_data - '__cutover_reason')).*
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'admin.user_organization'
  and not exists (select 1 from admin.user_organization x where x.user_organization_id = (a.row_data ->> 'user_organization_id')::uuid);

insert into admin.user_context
select (jsonb_populate_record(null::admin.user_context, a.row_data - '__cutover_reason')).*
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'admin.user_context'
  and not exists (select 1 from admin.user_context x where x.auth_user_id = (a.row_data ->> 'auth_user_id')::uuid);

insert into admin.user_activation_event overriding system value
select (jsonb_populate_record(null::admin.user_activation_event, a.row_data - '__cutover_reason')).*
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'admin.user_activation_event'
  and not exists (select 1 from admin.user_activation_event x where x.user_activation_event_id = (a.row_data ->> 'user_activation_event_id')::bigint);

insert into admin.user_invitation overriding system value
select (jsonb_populate_record(null::admin.user_invitation, a.row_data - '__cutover_reason')).*
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'admin.user_invitation'
  and not exists (select 1 from admin.user_invitation x where x.user_invitation_id = (a.row_data ->> 'user_invitation_id')::bigint);

insert into app_audit.user_login_session overriding system value
select (jsonb_populate_record(null::app_audit.user_login_session, a.row_data - '__cutover_reason')).*
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'app_audit.user_login_session'
  and not exists (select 1 from app_audit.user_login_session x where x.session_id::text = a.row_data ->> 'session_id');

insert into admin.user_role overriding system value
select (jsonb_populate_record(null::admin.user_role, a.row_data - '__cutover_reason')).*
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'admin.user_role'
  and not exists (select 1 from admin.user_role x where x.user_role_id = (a.row_data ->> 'user_role_id')::bigint);

-- Credentials and Auth identities were not archived. Fail closed after commit.
update auth.users u set banned_until = 'infinity'::timestamptz
from app_audit.cutover_deleted_row_archive a
where a.migration = '20261007102000' and a.table_name = 'auth.users'
  and u.id = (a.row_data ->> 'id')::uuid;

do $postcheck$
declare
  v_retained uuid;
  v_old_count integer;
  v_new_count integer;
begin
  select (row_data ->> 'retained_auth_user_id')::uuid into v_retained
  from app_audit.cutover_deleted_row_archive
  where migration = '20261007102000' and table_name = 'verification.20261007102000';
  if (select count(*) from auth.users u join app_audit.cutover_deleted_row_archive a on a.migration = '20261007102000' and a.table_name = 'auth.users' and u.id = (a.row_data ->> 'id')::uuid) <> 6
     or (select count(*) from admin.app_user u join app_audit.cutover_deleted_row_archive a on a.migration = '20261007102000' and a.table_name = 'admin.app_user' and u.auth_user_id = (a.row_data ->> 'auth_user_id')::uuid) <> 6 then
    raise exception 'Rollback did not restore all six application identity parents.';
  end if;
  select count(*) into v_old_count from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
  where ur.auth_user_id = v_retained and ur.status and ro.role_code = 'MFINADMIN';
  select count(*) into v_new_count from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
  where ur.auth_user_id = v_retained and ur.status and ro.role_code = 'MFIN_ADMIN';
  if v_old_count <> 41 or v_new_count <> 0 then
    raise exception 'Rollback did not restore the retained MFINADMIN assignment exactly (MFINADMIN %, MFIN_ADMIN %).', v_old_count, v_new_count;
  end if;
end $postcheck$;

delete from app_audit.cutover_deleted_row_archive where migration = '20261007102000';
do $tidy$ begin
  if not exists (select 1 from app_audit.cutover_deleted_row_archive) then
    drop table app_audit.cutover_deleted_row_archive;
  end if;
end $tidy$;

commit;
notify pgrst, 'reload schema';
