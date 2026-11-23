-- Rollback for 20260929100400_impersonation_role_gate.sql
--
-- Restores fn_start_impersonation_session to its pre-gate form -- the exact body captured live
-- from ftvphmlllttgtpmmgzvp -- and drops the gate helper.
--
-- ⚠️ RUNNING THIS WIDENS IMPERSONATION. Under the restored body, ANY role holding the
--    IMPERSONATION interface grant in an organization may act as any user in it. The whole point
--    of 20260929100400 is that this capability is not delegable by checkbox, so only run this if
--    the gate itself needs backing out.

begin;

set local check_function_bodies = off;

create or replace function admin.fn_start_impersonation_session(p_target_user_id bigint, p_organization_id bigint, p_reason text)
returns uuid
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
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
$function$;

revoke all on function admin.fn_start_impersonation_session(bigint, bigint, text) from public;
grant execute on function admin.fn_start_impersonation_session(bigint, bigint, text) to authenticated;

drop function if exists admin.fn_may_impersonate_in_org(bigint, bigint);

commit;

notify pgrst, 'reload schema';
