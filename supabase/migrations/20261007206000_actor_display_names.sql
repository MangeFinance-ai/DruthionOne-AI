-- Druthion One -- STAGE 5c of the admin.app_user decommissioning: "who is this Auth identity" for audit labels. (docs/APP-USER-DECOMMISSION-PLAN.md)
--
--   admin.fn_actor_display_names(p_auth_user_ids uuid[]) -> (auth_user_id, display_name, email)
--
-- Screens that print "created by / updated by / provisioned by" (organization applications, MFIN parties, role grants) used to SELECT admin.app_user for the name. The name now comes from the
-- employee record (or the platform name of a global System Administrator), resolved here -- and ONLY for identities the caller may legitimately see: the caller themself, anyone when the
-- caller is a global System Administrator, otherwise identities holding a membership in an organization the caller can access. An unknown or invisible id is simply absent from the result.
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_display_name_for(uuid,bigint)') is null or to_regprocedure('admin.fn_can_access_organization(bigint)') is null then
    raise exception '20261007206000 requires migration 20261007130000 and the existing organization helpers. Nothing was changed.';
  end if;
end $pre$;

create or replace function admin.fn_actor_display_names(p_auth_user_ids uuid[])
returns table(auth_user_id uuid, display_name text, email text)
language plpgsql stable security definer set search_path = admin, wfo, auth, pg_temp as $fn$
begin
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '42501';
  end if;
  if p_auth_user_ids is null or coalesce(array_length(p_auth_user_ids, 1), 0) = 0 then return; end if;
  return query
  select u.id,
         coalesce(admin.fn_display_name_for(u.id, null), u.email::text),
         u.email::text
  from auth.users u
  where u.id = any (p_auth_user_ids) and u.deleted_at is null
    and ( u.id = auth.uid()
          or admin.fn_global_admin_principal(auth.uid())
          or exists (select 1 from admin.user_organization uo where uo.auth_user_id = u.id and uo.status = true and admin.fn_can_access_organization(uo.organization_id)) );
end;
$fn$;
revoke all on function admin.fn_actor_display_names(uuid[]) from public, anon;
grant execute on function admin.fn_actor_display_names(uuid[]) to authenticated;
commit;
notify pgrst, 'reload schema';
