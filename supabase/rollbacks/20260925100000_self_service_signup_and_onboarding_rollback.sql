-- Rollback for 20260925100000_self_service_signup_and_onboarding.sql
--
-- ⚠️ Restoring app_user.organization_id to NOT NULL will fail if any app_user row created by
-- signup (via fn_signup_register_user) is still sitting between screen 1 and screen 2 -- i.e. has
-- organization_id NULL. Resolve those rows (delete the incomplete signups, or assign them an
-- organization) before running this:
--     select user_id, email, created_at from admin.app_user where organization_id is null;
--
-- Does not drop organization.organization_type / organization.time_zone or any role/
-- organization_role/role_application/organization_application/user_role/role_interface_privilege
-- row a completed onboarding already created -- those are real, in-use organization data, not
-- migration artifacts, and dropping them here would delete organizations customers are using.

begin;

drop function if exists admin.fn_complete_organization_onboarding(text, text, text, bigint, bigint, bigint, text, text, text, bigint[]);
drop function if exists admin.fn_signup_register_user(uuid, text, text, text);

do $$
begin
  if exists (select 1 from admin.app_user where organization_id is null) then
    raise exception 'Cannot restore app_user.organization_id NOT NULL: at least one app_user row still has organization_id NULL (an incomplete signup). Resolve those rows first -- see this file''s header.';
  end if;
end $$;

alter table admin.app_user alter column organization_id set not null;

comment on column admin.app_user.organization_id is
  'The signed-in app user''s primary organization. Never accept an organization id from a request body -- derive it here.';

commit;

notify pgrst, 'reload schema';
