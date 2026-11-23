-- Rollback for 20260928100000_switch_application_explicit_grant.sql
--
-- Restores fn_switch_application to the ROOT-only-for-admin form from
-- 20260927201200_switch_application_effective_entitlement.sql. Running this returns to a state
-- where a confirmed administrator cannot switch into any application except ROOT, even one they
-- hold a real, explicit grant for -- that is the defect 20260928100000 exists to fix, so only
-- run this if the fix itself needs to be backed out.

begin;

set local check_function_bodies = off;

create or replace function admin.fn_switch_application(p_application_id bigint)
returns void
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_user_id bigint;
  v_active_org_id bigint;
  v_authorized boolean;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if p_application_id is null then
    raise exception 'An application is required.';
  end if;

  select active_organization_id into v_active_org_id from admin.user_context where user_id = v_user_id;
  if v_active_org_id is null then
    raise exception 'No active organization. Switch organization before selecting an application.';
  end if;

  if not admin.fn_effective_organization_application(
    v_active_org_id,
    p_application_id
  ) then
    raise exception 'Application % is not available to the active organization.', p_application_id;
  end if;

  if admin.fn_is_confirmed_administrator() then
    v_authorized :=
      admin.fn_is_confirmed_administrator_in_org(v_active_org_id)
      and exists (
        select 1 from admin.application a
        where a.application_id = p_application_id
          and a.application_code = 'ROOT'
          and a.status = true
      );

    if not v_authorized then
      raise exception 'Platform administrators use the Administration application from Druthion Platform Operations.';
    end if;
  else
    select exists (
      select 1
      from admin.user_role ur
      join admin.organization_role orole
        on orole.organization_id = v_active_org_id and orole.role_id = ur.role_id and orole.status = true
      join admin.role_application ra
        on ra.role_id = ur.role_id and ra.application_id = p_application_id and ra.status = true
      where ur.user_id = v_user_id and ur.organization_id = v_active_org_id and ur.status = true
    ) into v_authorized;

    if not v_authorized then
      raise exception 'You are not authorized to use this application in the active organization.';
    end if;
  end if;

  insert into admin.user_context (user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, v_active_org_id, p_application_id, now())
  on conflict (user_id) do update
  set active_application_id = excluded.active_application_id,
      updated_at = now();
end;
$function$;

revoke all on function admin.fn_switch_application(bigint) from public;
grant execute on function admin.fn_switch_application(bigint) to authenticated;

commit;

notify pgrst, 'reload schema';
