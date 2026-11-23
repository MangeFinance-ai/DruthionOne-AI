-- Rollback for 20260930359000_role_hard_delete_dependency_oracle_fix.sql
--
-- Restores admin.fn_can_hard_delete_role and admin.fn_hard_delete_role to their exact
-- 20260930356000 pre-image bodies (hand-maintained table list; raises "Role % was not found." for
-- an already-removed role instead of an idempotent result; no correlation-id error handling). This
-- REOPENS the "preview says eligible, delete fails" gap for any dependency not on that hand-kept
-- list -- confirmed live: app_audit.access_change_audit. It also reopens a second, independent
-- defect the forward migration's own header documents: every `v_reasons := v_reasons ||
-- '<literal>'` line below raises `22P02: malformed array literal` instead of appending (PostgreSQL
-- resolves `text[] || <untyped literal>` to anyarray||anyarray, not anyarray||anyelement) -- this IS
-- the exact pre-20260930359000 body, bug included; a rollback's job is the prior state, not an
-- improved one. Run only if the forward migration itself is being reverted.

begin;

do $preflight$
begin
  if to_regprocedure('admin.fn_can_hard_delete_role(bigint)') is null
     or to_regprocedure('admin.fn_hard_delete_role(bigint,text)') is null then
    raise exception 'One or both target functions not found. Nothing was changed.';
  end if;
end $preflight$;

create or replace function admin.fn_can_hard_delete_role(p_role_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_reasons text[] := array[]::text[];
  v_role admin.role%rowtype;
begin
  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    return jsonb_build_object('eligible', false, 'reasons', jsonb_build_array('Role does not exist.'));
  end if;

  if admin.fn_is_platform_protected_role(p_role_id) then
    v_reasons := v_reasons || 'Role is platform-protected.';
  end if;
  if exists (select 1 from admin.user_role where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role has user assignments (active or historical).';
  end if;
  if exists (select 1 from admin.role_interface_privilege where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role has interface grants.';
  end if;
  if exists (select 1 from admin.organization_role where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role has organization enablements.';
  end if;
  if exists (select 1 from admin.role_application where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role has application authorization links.';
  end if;
  if exists (select 1 from admin.application where default_admin_role_code = v_role.role_code) then
    v_reasons := v_reasons || 'Role code is an application''s default admin role.';
  end if;
  if exists (select 1 from admin.access_change_audit where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role has access-change audit history that must be preserved.';
  end if;
  if exists (select 1 from admin.user_creation_request where requested_role_id = p_role_id) then
    v_reasons := v_reasons || 'Role is referenced by a user-creation request.';
  end if;
  if exists (select 1 from admin.user_creation_request_assignment where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role is referenced by a user-creation request assignment.';
  end if;
  if exists (select 1 from admin.role where parent_role_id = p_role_id) then
    v_reasons := v_reasons || 'Another role is contained under this one (parent_role_id).';
  end if;

  return jsonb_build_object('eligible', array_length(v_reasons, 1) is null, 'reasons', to_jsonb(v_reasons));
end;
$function$;

comment on function admin.fn_can_hard_delete_role(bigint) is 'Pre-20260930359000 body (20260930356000 version) restored by rollback.';

create or replace function admin.fn_hard_delete_role(p_role_id bigint, p_confirmation text)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_auth uuid := auth.uid();
  v_role admin.role%rowtype;
  v_eligibility jsonb;
begin
  if v_caller_auth is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if p_confirmation is distinct from 'DELETE' then
    raise exception 'Type DELETE exactly to confirm this permanent role deletion.';
  end if;

  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    raise exception 'Role % was not found.', p_role_id;
  end if;

  if not admin.fn_can_manage_role(p_role_id, 'DELETE') then
    raise exception 'You do not have permission to delete role %.', p_role_id using errcode = '42501';
  end if;

  v_eligibility := admin.fn_can_hard_delete_role(p_role_id);
  if not (v_eligibility ->> 'eligible')::boolean then
    raise exception 'Role % cannot be permanently deleted: %', v_role.role_code, (v_eligibility -> 'reasons')::text
      using errcode = '23503';
  end if;

  delete from admin.role_application where role_id = p_role_id;
  delete from admin.organization_role where role_id = p_role_id;
  delete from admin.role_interface_privilege where role_id = p_role_id;
  delete from admin.role where role_id = p_role_id;

  insert into admin.access_change_audit (action, actor_user_id, organization_id, role_id, created_at, actor_auth_user_id)
  values ('HARD_DELETE_ROLE', admin.fn_legacy_user_id_for(v_caller_auth), v_role.organization_id, null, now(), v_caller_auth);

  return jsonb_build_object('role_id', p_role_id, 'role_code', v_role.role_code, 'outcome', 'deleted');
end;
$function$;

comment on function admin.fn_hard_delete_role(bigint, text) is 'Pre-20260930359000 body (20260930356000 version) restored by rollback.';

do $postcheck$
declare v_src text;
begin
  v_src := pg_get_functiondef('admin.fn_can_hard_delete_role(bigint)'::regprocedure);
  if v_src like '%pg_constraint%' then
    raise exception 'Postcondition failed: catalog-driven walk still present after rollback. Rolling back the rollback.';
  end if;
  raise notice 'Rollback postcondition passed.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';
