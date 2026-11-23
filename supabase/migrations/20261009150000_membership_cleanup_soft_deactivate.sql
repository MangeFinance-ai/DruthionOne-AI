-- PROPOSED (NOT APPLIED) -- membership deactivation keeps role history; reactivation restores exactly what deactivation switched off.
-- TODAY (live, admin.fn_cleanup_membership_access): when a membership goes active -> inactive, or is deleted, EVERY admin.user_role row of that (login, organization) is DELETED -- all applications, modules and
-- interfaces, active AND inactive history, with no audit row; reactivating the membership brings nothing back. (Observed: 41 rows on 2026-10-09 for the temporary users, 2 for the test employee.)
-- PROPOSED: deactivation sets the ACTIVE rows inactive (status false, deactivated_at, updated_at) and records exactly those user_role_ids in app_audit.membership_role_deactivation_log. Reactivation (inactive ->
-- active) restores exactly the logged rows that are still inactive, one by one, skipping (and leaving logged) any that is no longer valid or would duplicate an active assignment. A hard DELETE of the membership
-- also deactivates (never deletes) the roles. Nothing else changes: same trigger, same SECURITY DEFINER / search_path. md5-guarded against the live definition captured 2026-10-09.
begin;
do $pre$ begin
  if md5(pg_get_functiondef('admin.fn_cleanup_membership_access()'::regprocedure)) <> '1b943f635310cbc2caaa033c277e51a3' then raise exception 'PRECONDITION: the live fn_cleanup_membership_access is not the definition this was generated from. Nothing was changed.'; end if;
  if to_regclass('app_audit.membership_role_deactivation_log') is not null then raise exception 'PRECONDITION: already applied. Nothing was changed.'; end if;
end $pre$;

create table app_audit.membership_role_deactivation_log (
  user_role_id bigint primary key, auth_user_id uuid not null, organization_id bigint not null,
  deactivated_at timestamptz not null default now(), restored_at timestamptz, skipped_reason text
);
alter table app_audit.membership_role_deactivation_log enable row level security;
revoke all on app_audit.membership_role_deactivation_log from public, anon, authenticated;

create or replace function admin.fn_cleanup_membership_access()
 returns trigger language plpgsql security definer set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_auth_user_id uuid; v_organization_id bigint; r record;
begin
  if tg_op = 'DELETE' then v_auth_user_id := old.auth_user_id; v_organization_id := old.organization_id;
  else v_auth_user_id := new.auth_user_id; v_organization_id := new.organization_id; end if;

  if tg_op = 'DELETE' or (old.status = true and new.status = false) then
    -- deactivate (never delete) the ACTIVE rows, and remember exactly which
    with d as (
      update admin.user_role ur set status = false, deactivated_at = now(), updated_at = now()
       where ur.auth_user_id = v_auth_user_id and ur.organization_id = v_organization_id and ur.status
      returning ur.user_role_id)
    insert into app_audit.membership_role_deactivation_log (user_role_id, auth_user_id, organization_id)
      select d.user_role_id, v_auth_user_id, v_organization_id from d
    on conflict (user_role_id) do update set deactivated_at = now(), restored_at = null, skipped_reason = null;
  elsif tg_op = 'UPDATE' and old.status = false and new.status = true then
    -- reactivate exactly the rows the deactivation switched off, one by one
    for r in select l.user_role_id from app_audit.membership_role_deactivation_log l join admin.user_role ur on ur.user_role_id = l.user_role_id
              where l.auth_user_id = v_auth_user_id and l.organization_id = v_organization_id and l.restored_at is null and not ur.status loop
      begin
        update admin.user_role ur set status = true, deactivated_at = null, updated_at = now() where ur.user_role_id = r.user_role_id;
        update app_audit.membership_role_deactivation_log set restored_at = now() where user_role_id = r.user_role_id;
      exception when others then
        update app_audit.membership_role_deactivation_log set skipped_reason = left(sqlerrm, 200) where user_role_id = r.user_role_id;
      end;
    end loop;
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end;
$function$;

do $post$ begin
  if pg_get_functiondef('admin.fn_cleanup_membership_access()'::regprocedure) ~* 'delete\s+from\s+admin\.user_role' then raise exception 'POSTCHECK: the function still deletes user_role rows. Rolling back.'; end if;
end $post$;
notify pgrst, 'reload schema';
commit;
