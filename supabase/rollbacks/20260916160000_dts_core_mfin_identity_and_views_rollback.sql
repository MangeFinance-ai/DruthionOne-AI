-- Rollback for 20260916160000_dts_core_mfin_identity_and_views.sql
--
-- Data note: dropping user_code, organization_type, and the actor/lifecycle columns DELETES
-- that data (there is no separate archive). If it must be preserved, export app_user, role,
-- role_interface_privilege, user_role and organization before running this. Everything else
-- (views, the retirement function, the two uniqueness rules) is pure structure -- no data loss
-- rolling those back.

begin;

-- PART 8 -- views
drop view if exists admin.v_organization_user_access;
drop view if exists admin.v_user_effective_access;
drop view if exists admin.v_organization_application_hierarchy;

-- PART 7 -- retirement function
drop function if exists admin.fn_retire_app_user(bigint);

-- PART 6 -- organization_application uniqueness
drop index if exists admin.uq_organization_application_one_default;
alter table admin.organization_application drop constraint if exists uq_organization_application_pair;

-- PART 5 -- user_role lifecycle columns
alter table admin.user_role
  drop column if exists deactivated_at,
  drop column if exists activated_at,
  drop column if exists assigned_at,
  drop column if exists assigned_by;

-- PART 4 -- role / role_interface_privilege actor columns
alter table admin.role_interface_privilege
  drop column if exists updated_by,
  drop column if exists created_by;
alter table admin.role
  drop column if exists updated_by,
  drop column if exists created_by;

-- PART 3 -- organization type + actor columns
alter table admin.organization drop constraint if exists chk_organization_type;
alter table admin.organization
  drop column if exists updated_by,
  drop column if exists created_by,
  drop column if exists organization_type;

-- PART 2 (login/logout stamping) -- restore fn_record_login_event / fn_record_logout_event to
-- the shape 20260916140000_user_login_session_activity.sql left them in (no app_user stamping).
create or replace function admin.fn_record_login_event(
  p_session_id text,
  p_organization_id bigint,
  p_application_id bigint
)
returns app_audit.user_login_session
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_headers json;
  v_row app_audit.user_login_session;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;
  if coalesce(btrim(p_session_id), '') = '' then raise exception 'A session id is required.'; end if;

  begin
    v_headers := current_setting('request.headers', true)::json;
  exception when others then
    v_headers := null;
  end;

  insert into app_audit.user_login_session (
    app_user_id, organization_id, application_id, session_id, login_at, last_activity_at,
    ip_address, user_agent, event_type
  ) values (
    v_caller_user_id, p_organization_id, p_application_id, p_session_id, now(), now(),
    nullif(split_part(coalesce(v_headers->>'x-forwarded-for', ''), ',', 1), ''),
    nullif(v_headers->>'user-agent', ''), 'LOGIN'
  )
  on conflict (session_id) do update
  set organization_id = excluded.organization_id, application_id = excluded.application_id,
      last_activity_at = now()
  returning * into v_row;

  return v_row;
end;
$$;

create or replace function admin.fn_record_logout_event(p_session_id text)
returns void
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

  update app_audit.user_login_session
  set logout_at = now(), last_activity_at = now(), event_type = 'LOGOUT'
  where session_id = p_session_id and app_user_id = v_caller_user_id and logout_at is null;
end;
$$;

-- PART 2 -- app_user identity/lifecycle columns + immutability trigger
drop trigger if exists trg_app_user_code_immutable on admin.app_user;
drop function if exists admin.fn_app_user_code_immutable();
alter table admin.app_user drop constraint if exists uq_app_user_user_code;
alter table admin.app_user
  drop column if exists last_logout_at,
  drop column if exists last_login_at,
  drop column if exists retired_at,
  drop column if exists expiry_date,
  drop column if exists activated_at,
  drop column if exists created_by_user_id,
  drop column if exists requested_at,
  drop column if exists requested_by_user_id,
  drop column if exists address,
  drop column if exists phone,
  drop column if exists work_email,
  drop column if exists personal_email,
  drop column if exists user_code;

commit;

notify pgrst, 'reload schema';
