-- Credential-reset authorization for the set-user-password Edge Function (Backend Phase 1.1 follow-up).
--
-- DEPENDS ON 20260930230000_auth_uuid_identity_core.sql (fn_auth_user_is_active and the (uuid) overload of
-- fn_effective_interface_privileges). Neither migration has been applied to any database as of this file's
-- authorship (verified read-only against the live DruthionOne database on 2026-09-24). Apply 230000 first.
--
-- WHY THIS EXISTS. set-user-password let a delegated administrator set ANY password on any user whose HOME
-- organization the administrator could manage (fn_can_manage_user_organization on app_user.organization_id).
-- That check says nothing about what the TARGET can do: an Organization Admin could reset the password of a
-- platform administrator (or of a peer, or of someone who also administers an organization the caller has
-- no standing in) whose home organization happened to be theirs, and then sign in as them. That is an
-- account takeover by privilege escalation. It also disclosed which user ids exist (404 vs 403).
--
-- THE RULE (decided 2026-09-24; conservative on purpose). The caller may reset the target's credentials only when
--   1. the caller is an ACTIVE account (admin.fn_auth_user_is_active) and the target has a linked login;
--   2. the target is not the caller (a login never resets its own credentials through the administrative
--      path -- use the account's own password change);
--   3. the caller may manage users in the target's HOME organization (fn_can_manage_user_organization,
--      'UPDATE') -- the check the Edge Function used before, kept; and
--   4. the caller STRICTLY DOMINATES the target across every organization where the target holds any
--      standing (home organization, active membership, or an active role): in each such organization the
--      target's effective interface privileges are a SUBSET of the caller's, and in at least one the
--      caller holds something the target does not. Equal privilege therefore fails (peers cannot reset
--      each other; one platform administrator cannot reset another), and a target who administers an
--      organization the caller has no standing in fails.
--   Effective privileges are exactly what the platform already enforces -- fn_effective_interface_privileges
--   (Auth UUID keyed; FULL_ACCESS expanded; platform-administrator blanket grant; provisioning invariant).
--
-- NON-ENUMERATING BY CONSTRUCTION. Every failure -- no such user, no linked login, self, no standing,
-- insufficient dominance -- returns the same boolean false. The Edge Function turns false into one message.
--
-- KNOWN LIMITS (deliberate): a platform administrator can reset any NON-administrator; nobody can reset a
-- platform administrator through this path (do it in the Supabase dashboard). Existing sessions of the
-- target are not revoked here -- the JS admin API has no revoke-by-user call; see the closure report.

begin;

do $$
begin
  if to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)') is null
     or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception '20260930240000 requires 20260930230000_auth_uuid_identity_core.sql to be applied first.';
  end if;
end $$;

create or replace function admin.fn_can_reset_user_credentials(p_target_user_id bigint)
returns boolean
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller uuid := auth.uid();
  v_target uuid;
  v_home   bigint;
  v_org    bigint;
  v_more   boolean := false;
begin
  if v_caller is null or p_target_user_id is null then
    return false;
  end if;
  if not admin.fn_auth_user_is_active(v_caller) then
    return false;
  end if;

  -- The target's Auth identity and home organization. Reading admin.app_user here is the same boundary
  -- translation (frontend-supplied bigint -> Auth UUID) the access-control RPCs perform; nothing below is
  -- decided by profile fields.
  select au.auth_user_id, au.organization_id
    into v_target, v_home
  from admin.app_user au
  where au.user_id = p_target_user_id;

  if not found or v_target is null or v_home is null then
    return false;
  end if;

  if v_target = v_caller then
    return false;
  end if;

  if not admin.fn_can_manage_user_organization(v_home, 'UPDATE') then
    return false;
  end if;

  for v_org in
    select v_home
    union
    select ur.organization_id from admin.user_role ur
     where ur.auth_user_id = v_target and ur.status = true and ur.organization_id is not null
    union
    select uo.organization_id from admin.user_organization uo
     where uo.auth_user_id = v_target and uo.status = true and uo.organization_id is not null
  loop
    -- (a) the target must not hold any effective privilege the caller lacks in this organization
    if exists (
      select 1
      from admin.fn_effective_interface_privileges(v_target, v_org) t
      where not exists (
        select 1
        from admin.fn_effective_interface_privileges(v_caller, v_org) c
        where c.interface_id = t.interface_id and c.privilege_id = t.privilege_id
      )
    ) then
      return false;
    end if;

    -- (b) remember whether the caller holds strictly more than the target in at least one organization
    if not v_more and exists (
      select 1
      from admin.fn_effective_interface_privileges(v_caller, v_org) c
      where not exists (
        select 1
        from admin.fn_effective_interface_privileges(v_target, v_org) t
        where t.interface_id = c.interface_id and t.privilege_id = c.privilege_id
      )
    ) then
      v_more := true;
    end if;
  end loop;

  return v_more;
end;
$function$;

-- EXECUTE privileges, stated explicitly. The Edge Function calls this with the CALLER's JWT (role
-- authenticated); it must not be callable anonymously, and service_role has no reason to call it (the
-- decision is about the caller's own identity, which a service-role call does not have).
revoke all on function admin.fn_can_reset_user_credentials(bigint) from public, anon, authenticated, service_role;
grant  execute on function admin.fn_can_reset_user_credentials(bigint) to authenticated, postgres;

-- POST-CONDITIONS -- rolled back with the transaction if any is false.
do $$
begin
  if has_function_privilege('anon', 'admin.fn_can_reset_user_credentials(bigint)'::regprocedure, 'EXECUTE') then
    raise exception 'Post-condition failed: anon can EXECUTE admin.fn_can_reset_user_credentials.';
  end if;
  if has_function_privilege('service_role', 'admin.fn_can_reset_user_credentials(bigint)'::regprocedure, 'EXECUTE') then
    raise exception 'Post-condition failed: service_role can EXECUTE admin.fn_can_reset_user_credentials.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_can_reset_user_credentials(bigint)'::regprocedure, 'EXECUTE') then
    raise exception 'Post-condition failed: authenticated cannot EXECUTE admin.fn_can_reset_user_credentials.';
  end if;
end $$;

commit;
