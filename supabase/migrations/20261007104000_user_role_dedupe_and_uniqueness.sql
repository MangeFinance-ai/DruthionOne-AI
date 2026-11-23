-- Druthion One -- STAGE 1c of the admin.app_user decommissioning: ONE effective assignment per (login, organization, role, application, module, interface). (docs/APP-USER-DECOMMISSION-PLAN.md)
--
-- AUTHORIZED BY THE OWNER (2026-10-07). admin.user_role stores one row per INTERFACE of a role assignment, so the uniqueness key of an effective grant is
--     (auth_user_id, organization_id, role_id, application_id, module_id, interface_id)  WHERE status
-- (application and module are part of the key because the same role can reach an interface through more than one application path; roles are NEVER combined across organizations, and inactive
-- rows are history, not duplicates). The live table holds duplicate ACTIVE rows (170 groups / 437 surplus rows in the last preview): the evaluators already treat them as one grant, so removing
-- the surplus changes no access -- this migration PROVES that: the set of distinct active keys per login is identical before and after.
--
-- Deterministic keeper per group: the earliest created_at, then the lowest user_role_id. Every removed row is archived in app_audit.cutover_deleted_row_archive (owner-only) for the rollback.
-- Re-runnable. Provisioning functions become idempotent against this index in 20261007197000.
begin;

create table if not exists app_audit.cutover_deleted_row_archive (
  archive_id  bigint generated always as identity primary key,
  migration   text        not null,
  table_name  text        not null,
  row_data    jsonb       not null,
  archived_at timestamptz not null default now()
);
alter table app_audit.cutover_deleted_row_archive enable row level security;
revoke all on app_audit.cutover_deleted_row_archive from public, anon, authenticated;

do $main$
declare
  v_before bigint; v_after bigint; v_groups bigint; v_removed bigint; v_admin uuid; v_admin_before bigint; v_admin_after bigint;
begin
  select id into v_admin from auth.users where lower(email::text) = 'admin@druthion.com' and deleted_at is null;
  if v_admin is null then raise exception 'The administrator Auth account (admin@druthion.com) was not found. Nothing was changed.'; end if;
  if not exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ADMIN' and r.organization_id is null where ur.auth_user_id = v_admin and ur.status) then
    raise exception 'The administrator does not hold the global ADMIN role. Nothing was changed.';
  end if;

  select count(*) into v_before from (select distinct auth_user_id, organization_id, role_id, application_id, module_id, interface_id from admin.user_role where status) k;
  select count(*) into v_admin_before from (select distinct organization_id, role_id, application_id, module_id, interface_id from admin.user_role where status and auth_user_id = v_admin) k;

  create temporary table _dup_surplus on commit drop as
  select user_role_id from (
    select user_role_id, row_number() over (partition by auth_user_id, organization_id, role_id, application_id, module_id, interface_id order by created_at, user_role_id) as rn
    from admin.user_role where status
  ) x where rn > 1;
  select count(*) into v_removed from _dup_surplus;
  select count(*) into v_groups from (select 1 from admin.user_role where status group by auth_user_id, organization_id, role_id, application_id, module_id, interface_id having count(*) > 1) g;

  insert into app_audit.cutover_deleted_row_archive (migration, table_name, row_data)
    select '20261007104000', 'admin.user_role', to_jsonb(ur) from admin.user_role ur join _dup_surplus s using (user_role_id);
  -- a controlled, archived removal: do not let the role-scope / audit triggers react to it
  set local session_replication_role = replica;
  delete from admin.user_role where user_role_id in (select user_role_id from _dup_surplus);
  set local session_replication_role = origin;

  select count(*) into v_after from (select distinct auth_user_id, organization_id, role_id, application_id, module_id, interface_id from admin.user_role where status) k;
  select count(*) into v_admin_after from (select distinct organization_id, role_id, application_id, module_id, interface_id from admin.user_role where status and auth_user_id = v_admin) k;
  if v_after <> v_before then raise exception 'Deduplication changed the set of effective grants (% -> %). Nothing was changed.', v_before, v_after; end if;
  if v_admin_after <> v_admin_before then raise exception 'Deduplication changed the administrator''s effective grants. Nothing was changed.'; end if;
  raise notice 'user_role: % duplicate groups, % surplus rows removed; % distinct effective grants unchanged.', v_groups, v_removed, v_after;
end $main$;

create unique index if not exists uq_user_role_active_assignment
  on admin.user_role (auth_user_id, organization_id, role_id, application_id, module_id, interface_id) where status;

commit;
notify pgrst, 'reload schema';
