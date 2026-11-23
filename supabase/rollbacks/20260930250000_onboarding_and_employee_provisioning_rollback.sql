-- Rollback for 20260930250000_onboarding_and_employee_provisioning.sql.
--
-- WHAT THIS REVERSES: only what that migration introduces or replaces --
--   * restores admin.fn_provision_app_user_from_request(bigint) to its 20260930230000 body (the migration replaced it
--     with a refusing stub); the body is taken from the 20260930230000 migration file and md5-guarded below;
--   * drops the 8 functions the migration introduces;
--   * reverts the one DATA change: admin.application.default_admin_role_code for the Administration Hub
--     (application_code 'ROOT') goes back to NULL, but ONLY where it is still 'DTS_CORE_ADMIN'.
--
-- IRREVERSIBLE / NOT REVERSED -- read before relying on this file:
--   L1. NO DATA CREATED BY THE WORKFLOWS IS REMOVED. Organizations, login profiles, memberships, role grants,
--       employees and ASSIGN audit rows written while the migration was applied stay. In particular every
--       DTS_CORE_ADMIN grant made to an Organization Administrator remains a real grant; if that is not wanted,
--       remove it with Access Control / admin.fn_remove_access. This file will not silently delete tenant data.
--   L2. ORDER WITH THE EDGE FUNCTIONS. onboard-organization, provision-employee and provision-app-user call the
--       functions dropped here. Redeploy the previous Edge Function versions FIRST, or every onboarding, employee
--       login provisioning and request provisioning fails closed until they are.
--   L3. The retired one-argument request RPC is restored to its 20260930230000 behaviour -- which creates an
--       app_user with an organization_id BEFORE any Auth user or primary membership exists (the defect this
--       migration exists to remove). Rolling back deliberately reopens it.
--
-- Safe to run when the migration was never applied: the guard accepts either body, every DROP is IF EXISTS.

begin;

do $$
declare
  v_cur text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_cur from pg_proc p where p.oid = to_regprocedure('admin.fn_provision_app_user_from_request(bigint)');
  if v_cur is null then
    raise exception 'Rollback guard: admin.fn_provision_app_user_from_request(bigint) does not exist.';
  end if;
  if v_cur <> '368e5a313ac2038741a77c3f712f5438' and v_cur <> '15073f9d039d0d49c1e464f2bf8dc549' then
    raise exception 'Rollback guard: admin.fn_provision_app_user_from_request(bigint) has been changed since 20260930250000 (current md5 %). Restoring the 20260930230000 body would overwrite that change.', v_cur;
  end if;
end $$;

create or replace function admin.fn_provision_app_user_from_request(p_request_id bigint)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
  v_login_email text;
  v_new_user_id bigint;
  v_sequence text;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may provision an App User from a request.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status <> 'Approved' then
    raise exception 'Only an Approved request can be provisioned (this one is %).', v_row.status;
  end if;

  v_login_email := lower(coalesce(nullif(btrim(v_row.work_email), ''), v_row.personal_email));

  if exists (select 1 from admin.app_user where lower(email) = v_login_email) then
    raise exception 'An app user with this email already exists.';
  end if;

  v_sequence := pg_get_serial_sequence('admin.app_user', 'user_id');
  v_new_user_id := nextval(v_sequence);

  insert into admin.app_user (user_id, organization_id, email, display_name, first_name, last_name, status, user_code)
  overriding system value
  values (v_new_user_id, v_row.requested_organization_id, v_login_email, v_row.display_name, v_row.first_name, v_row.last_name, true, 'USR' || lpad(v_new_user_id::text, 6, '0'));

  update admin.user_creation_request
  set status = 'Provisioned', provisioned_by_user_id = v_caller_user_id, provisioned_by_auth_user_id = auth.uid(), provisioned_at = now(), created_app_user_id = v_new_user_id
  where user_creation_request_id = p_request_id;

  -- ⚠️ 20260930220000: CLOSES THE EMPLOYEE-LOGIN LOOP. This request may have come from
  --    wfo.fn_request_employee_login (requesting_employee_id set), in which case the employee row
  --    wfo.fn_hire_employee already created still has app_user_id null -- this is the one and
  --    only place that back-fill happens, guarded by "still unlinked" so a request approved
  --    twice, or a race with a manual Link Existing Login, can never overwrite an existing link.
  -- ⚠️ 20260930230000: also sets auth_user_id from the just-inserted app_user row. It is null at
  --    this exact moment for this flow -- provision-app-user (the invitation Edge Function) is
  --    what actually links admin.app_user.auth_user_id, afterward -- but writing it here too
  --    keeps this function correct if that ever changes, at zero cost today.
  if v_row.requesting_employee_id is not null then
    update wfo.wfo_employee
    set app_user_id = v_new_user_id,
        auth_user_id = (select au.auth_user_id from admin.app_user au where au.user_id = v_new_user_id)
    where employee_id = v_row.requesting_employee_id
      and organization_id = v_row.requested_organization_id
      and app_user_id is null;
  end if;

  return jsonb_build_object('app_user_id', v_new_user_id, 'email', v_login_email);
end;
$function$;

drop function if exists admin.fn_provision_app_user_from_request(bigint, uuid);
drop function if exists admin.fn_complete_organization_setup(jsonb);
drop function if exists wfo.fn_provision_employee(jsonb);
drop function if exists wfo.fn_eligible_logins_for_employee(text);
drop function if exists wfo.fn_can_provision_employee(boolean);
drop function if exists wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb);
drop function if exists admin.fn_ensure_organization_application(bigint, bigint);
drop function if exists admin.fn_create_login_profile(uuid, bigint, text, text, text, text, text, text, text, text);

update admin.application
   set default_admin_role_code = null
 where application_code = 'ROOT'
   and default_admin_role_code = 'DTS_CORE_ADMIN';

do $$
declare
  v_cur text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_cur from pg_proc p where p.oid = to_regprocedure('admin.fn_provision_app_user_from_request(bigint)');
  if v_cur is distinct from '15073f9d039d0d49c1e464f2bf8dc549' then
    raise exception 'Rollback post-condition failed: the one-argument function was not restored.';
  end if;
  if to_regprocedure('admin.fn_provision_app_user_from_request(bigint,uuid)') is not null
     or to_regprocedure('admin.fn_complete_organization_setup(jsonb)') is not null
     or to_regprocedure('wfo.fn_provision_employee(jsonb)') is not null
     or to_regprocedure('wfo.fn_eligible_logins_for_employee(text)') is not null
     or to_regprocedure('wfo.fn_can_provision_employee(boolean)') is not null
     or to_regprocedure('wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)') is not null
     or to_regprocedure('admin.fn_ensure_organization_application(bigint,bigint)') is not null
     or to_regprocedure('admin.fn_create_login_profile(uuid,bigint,text,text,text,text,text,text,text,text)') is not null then
    raise exception 'Rollback post-condition failed: an introduced function is still present.';
  end if;
  if exists (select 1 from admin.application where application_code = 'ROOT' and default_admin_role_code = 'DTS_CORE_ADMIN') then
    raise exception 'Rollback post-condition failed: the Administration Hub is still wired to DTS_CORE_ADMIN.';
  end if;
end $$;

commit;
