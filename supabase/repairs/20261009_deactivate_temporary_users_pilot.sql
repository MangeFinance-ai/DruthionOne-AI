-- Pilot repair (owner-approved 2026-10-09, project ftvphmlllttgtpmmgzvp pilot/test only): deactivate the SIX approved temporary test logins by exact Auth UUID.
-- Memberships and role assignments are switched OFF (history kept; nothing deleted; the Auth accounts are not touched). The rows changed are recorded for the rollback.
-- Exact set (legacy ids 9-14): Apple Admin, Tejasri Mulabachala, Harry Potter, Spider Man, Wanda Witch, Bruce Lee. The administrator and every employee are excluded by precondition.
begin;
create temporary table _t(auth_user_id uuid primary key) on commit drop;
insert into _t values ('4677a9c9-2fea-4b17-8962-380673510b2c'), ('68b71d6f-ea21-462d-afbb-29cbb53b29a1'), ('54eaa4a4-5c55-41ea-b2ca-fd78d6b9936b'),
  ('a8346690-3a46-42c6-8517-1d77b55b1ec7'), ('3b7d53c5-3ba0-4a20-a9fc-88e4c54610a1'), ('8c488b67-dd83-407f-8edd-8a1434ae19c5');

do $pre$ declare v_n int; begin
  select count(*) into v_n from _t join auth.users u on u.id = _t.auth_user_id;
  if v_n <> 6 then raise exception 'PRECONDITION: % of the 6 Auth accounts exist. Nothing was changed.', v_n; end if;
  if exists (select 1 from _t join wfo.wfo_employee e on e.auth_user_id = _t.auth_user_id) then raise exception 'PRECONDITION: a target is a retained employee. Nothing was changed.'; end if;
  if exists (select 1 from _t where auth_user_id = '7be41578-ef59-4acd-8bf8-0aa32b3f1cff') or exists (select 1 from _t join admin.user_role ur on ur.auth_user_id = _t.auth_user_id and ur.status join admin.role r on r.role_id = ur.role_id and r.role_code = 'ADMIN') then raise exception 'PRECONDITION: a target is or holds the administrator role. Nothing was changed.'; end if;
  if to_regclass('app_audit.temp_user_deactivation_archive_20261009') is not null then raise exception 'PRECONDITION: archive already exists. Nothing was changed.'; end if;
end $pre$;

create table app_audit.temp_user_deactivation_archive_20261009 (kind text not null, row_id text not null, auth_user_id uuid not null, archived_at timestamptz not null default now(), primary key (kind, row_id));
alter table app_audit.temp_user_deactivation_archive_20261009 enable row level security;
revoke all on app_audit.temp_user_deactivation_archive_20261009 from public, anon, authenticated;

insert into app_audit.temp_user_deactivation_archive_20261009 select 'user_organization', uo.user_organization_id::text, uo.auth_user_id from admin.user_organization uo join _t using (auth_user_id) where uo.status;
insert into app_audit.temp_user_deactivation_archive_20261009 select 'user_role', ur.user_role_id::text, ur.auth_user_id from admin.user_role ur join _t using (auth_user_id) where ur.status;

update admin.user_organization uo set status = false, updated_at = now() from _t where uo.auth_user_id = _t.auth_user_id and uo.status;
update admin.user_role ur set status = false, deactivated_at = now(), updated_at = now() from _t where ur.auth_user_id = _t.auth_user_id and ur.status;

do $post$ begin
  if exists (select 1 from _t join admin.user_organization uo using (auth_user_id) where uo.status) or exists (select 1 from _t join admin.user_role ur using (auth_user_id) where ur.status) then raise exception 'POSTCHECK: a target still has an active membership or role. Rolling back.'; end if;
  if not exists (select 1 from auth.users where id = '7be41578-ef59-4acd-8bf8-0aa32b3f1cff') or (select count(*) from admin.user_role where status and auth_user_id = '7be41578-ef59-4acd-8bf8-0aa32b3f1cff') < 130 then raise exception 'POSTCHECK: administrator state changed. Rolling back.'; end if;
end $post$;
notify pgrst, 'reload schema';
commit;
