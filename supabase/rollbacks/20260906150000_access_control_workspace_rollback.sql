-- Rollback for supabase/migrations/20260906150000_access_control_workspace.sql
--
-- Plain SQL script, not a migration -- Supabase does not auto-run it. Run
-- manually (SQL editor or `psql -f`) only if you need to undo that migration.
-- Removes only what it added, and restores fn_start_impersonation_session to
-- its pre-migration behavior (as defined in
-- 20260904120000_add_impersonation_and_privilege_matrix.sql).
--
-- IMPERSONATION.parent_interface_id is restored to `null` because a direct
-- read-only query this session, taken before any draft of the forward
-- migration existed, confirmed it was `null` at that time -- not a guess.
--
-- Does NOT remove the Administrator backfill's user_role rows (PART 1 of the
-- forward migration): those rows are indistinguishable from rows an
-- administrator could have created by hand afterward, and removing them
-- could delete legitimate, separately-created access. If you need to fully
-- undo the backfill too, delete user_role rows for role_code='ADMIN' whose
-- interface_id belongs to the five ACCESS_* codes below -- do this only if
-- you're certain nothing else depends on them.

begin;

-- Part 10 -- password admin audit table
drop policy if exists password_admin_audit_select on app_audit.password_admin_audit;
drop table if exists app_audit.password_admin_audit;

-- Part 9 -- RLS: drop every policy this migration created, then disable RLS
-- on each table (returning it to its pre-migration, fully-open state).
drop policy if exists city_delete on admin.city;
drop policy if exists city_update on admin.city;
drop policy if exists city_insert on admin.city;
drop policy if exists city_select on admin.city;
alter table admin.city disable row level security;

drop policy if exists state_delete on admin.state;
drop policy if exists state_update on admin.state;
drop policy if exists state_insert on admin.state;
drop policy if exists state_select on admin.state;
alter table admin.state disable row level security;

drop policy if exists country_delete on admin.country;
drop policy if exists country_update on admin.country;
drop policy if exists country_insert on admin.country;
drop policy if exists country_select on admin.country;
alter table admin.country disable row level security;

drop policy if exists role_interface_privilege_delete on admin.role_interface_privilege;
drop policy if exists role_interface_privilege_update on admin.role_interface_privilege;
drop policy if exists role_interface_privilege_insert on admin.role_interface_privilege;
drop policy if exists role_interface_privilege_select on admin.role_interface_privilege;
alter table admin.role_interface_privilege disable row level security;

drop policy if exists privilege_delete on admin.privilege;
drop policy if exists privilege_update on admin.privilege;
drop policy if exists privilege_insert on admin.privilege;
drop policy if exists privilege_select on admin.privilege;
alter table admin.privilege disable row level security;

drop policy if exists role_delete on admin.role;
drop policy if exists role_update on admin.role;
drop policy if exists role_insert on admin.role;
drop policy if exists role_select on admin.role;
alter table admin.role disable row level security;

drop policy if exists application_interface_delete on admin.application_interface;
drop policy if exists application_interface_update on admin.application_interface;
drop policy if exists application_interface_insert on admin.application_interface;
drop policy if exists application_interface_select on admin.application_interface;
alter table admin.application_interface disable row level security;

drop policy if exists application_module_delete on admin.application_module;
drop policy if exists application_module_update on admin.application_module;
drop policy if exists application_module_insert on admin.application_module;
drop policy if exists application_module_select on admin.application_module;
alter table admin.application_module disable row level security;

drop policy if exists application_delete on admin.application;
drop policy if exists application_update on admin.application;
drop policy if exists application_insert on admin.application;
drop policy if exists application_select on admin.application;
alter table admin.application disable row level security;

drop policy if exists organization_delete on admin.organization;
drop policy if exists organization_update on admin.organization;
drop policy if exists organization_insert on admin.organization;
drop policy if exists organization_select on admin.organization;
alter table admin.organization disable row level security;

drop policy if exists user_role_delete on admin.user_role;
drop policy if exists user_role_update on admin.user_role;
drop policy if exists user_role_insert on admin.user_role;
drop policy if exists user_role_select on admin.user_role;
alter table admin.user_role disable row level security;

drop policy if exists app_user_delete on admin.app_user;
drop policy if exists app_user_update on admin.app_user;
drop policy if exists app_user_insert on admin.app_user;
drop policy if exists app_user_select on admin.app_user;
alter table admin.app_user disable row level security;

drop function if exists admin.fn_can_view_app_user(bigint, bigint, text[]);
drop function if exists admin.fn_has_interface_privilege_in_org(bigint, text[], text);
drop function if exists admin.fn_caller_user_id();
drop function if exists admin.fn_is_active_app_user();
drop function if exists admin.fn_has_any_interface_privilege(text[], text);

-- Part 8 -- restore fn_start_impersonation_session to its pre-migration body
create or replace function admin.fn_start_impersonation_session(
  p_target_user_id bigint,
  p_organization_id bigint,
  p_reason text
)
returns uuid
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_initiator_id bigint;
  v_has_impersonation_grant boolean;
  v_target_in_org boolean;
  v_scope jsonb;
  v_session_id uuid;
begin
  if p_target_user_id is null or p_organization_id is null then
    raise exception 'Target user and organization are required.';
  end if;

  if p_reason is null or length(btrim(p_reason)) = 0 then
    raise exception 'A reason is required to start an impersonation session.';
  end if;

  select user_id into v_initiator_id
  from admin.app_user
  where auth_user_id = auth.uid() and status = true;

  if v_initiator_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if v_initiator_id = p_target_user_id then
    raise exception 'You cannot impersonate yourself.';
  end if;

  select exists (
    select 1
    from admin.fn_effective_interface_privileges(v_initiator_id, p_organization_id) fp
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    where ai.interface_code = 'IMPERSONATION'
  ) into v_has_impersonation_grant;

  if not v_has_impersonation_grant then
    raise exception 'You do not have permission to impersonate users in this organization.';
  end if;

  select exists (
    select 1 from admin.user_role ur
    where ur.user_id = p_target_user_id
      and ur.organization_id = p_organization_id
      and ur.status = true
  ) into v_target_in_org;

  if not v_target_in_org then
    raise exception 'Target user does not belong to the specified organization.';
  end if;

  v_scope := admin.fn_impersonation_scope(v_initiator_id, p_target_user_id, p_organization_id);
  v_session_id := gen_random_uuid();

  insert into app_audit.impersonation_audit
    (session_id, initiator_user_id, target_user_id, organization_id, reason, effective_scope, start_time, outcome)
  values
    (v_session_id, v_initiator_id, p_target_user_id, p_organization_id, p_reason, v_scope, now(), 'STARTED');

  return v_session_id;
end;
$$;

revoke all on function admin.fn_start_impersonation_session(bigint, bigint, text) from public;
grant execute on function admin.fn_start_impersonation_session(bigint, bigint, text) to authenticated;

-- Part 7 -- self-profile RPC
drop function if exists admin.fn_update_own_profile(text, text, text, text, timestamptz);

-- Part 6 -- atomic custom-role creation
drop function if exists admin.fn_create_role_and_assign(text, text, text, jsonb, bigint[], bigint[]);

-- Part 5 -- atomic role-grants save
drop function if exists admin.fn_save_role_grants(bigint, jsonb, bigint[]);

-- Part 4 -- role-permission-change sync
drop function if exists admin.fn_sync_role_holders(bigint);

-- Part 3 -- bulk assignment RPC
drop function if exists admin.fn_assign_access(bigint[], bigint[], bigint);

-- Part 2 -- confirmed-administrator helper
drop function if exists admin.fn_is_confirmed_administrator();

-- Part 1 -- Access Control child interfaces (only removes grants/interfaces
-- this migration created; restores IMPERSONATION's parent to null per the
-- confirmed pre-migration state noted above; does NOT remove the
-- Administrator backfill user_role rows -- see the note at the top).
update admin.application_interface
set parent_interface_id = null
where interface_code = 'IMPERSONATION';

delete from admin.role_interface_privilege
where interface_id in (
  select interface_id from admin.application_interface
  where interface_code in ('ACCESS_ASSIGNMENTS', 'ACCESS_ROLE_PERMISSIONS', 'ACCESS_USER_ASSIGNMENTS', 'ACCESS_EFFECTIVE_ACCESS', 'ACCESS_DATA_ACCESS')
)
and role_id in (select role_id from admin.role where role_code = 'ADMIN');

delete from admin.application_interface
where interface_code in ('ACCESS_ASSIGNMENTS', 'ACCESS_ROLE_PERMISSIONS', 'ACCESS_USER_ASSIGNMENTS', 'ACCESS_EFFECTIVE_ACCESS', 'ACCESS_DATA_ACCESS');

commit;
