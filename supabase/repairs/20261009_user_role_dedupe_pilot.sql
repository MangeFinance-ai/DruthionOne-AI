-- Pilot repair: ONE active user_role row per effective assignment. Owner-approved 2026-10-09 for project ftvphmlllttgtpmmgzvp (pilot/test) ONLY.
-- admin.user_role stores one row per INTERFACE, so the uniqueness key is (auth_user_id, organization_id, role_id, application_id, module_id, interface_id) WHERE status
-- (the same key as repo migration 20261007104000; a coarser key would delete real grants). Surplus rows are ARCHIVED then DEACTIVATED (history kept, nothing deleted), with
-- triggers and RLS untouched (no session_replication_role). Keeper per group: earliest created_at, then lowest user_role_id.
-- PROOF inside the transaction: the set of distinct active keys and every login's effective interface privileges are identical before and after; otherwise everything rolls back.
begin;

do $pre$ begin
  if to_regclass('app_audit.user_role_dedupe_archive_20261009') is not null then raise exception 'PRECONDITION: the archive table already exists. Nothing was changed.'; end if;
  if exists (select 1 from pg_indexes where schemaname = 'admin' and indexname = 'uq_user_role_active_assignment') then raise exception 'PRECONDITION: uq_user_role_active_assignment already exists. Nothing was changed.'; end if;
  if to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)') is null then raise exception 'PRECONDITION: the effective-privilege evaluator is missing. Nothing was changed.'; end if;
  if pg_get_userbyid((select proowner from pg_proc where oid = to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)'))) <> 'postgres' or current_user <> 'postgres' then raise exception 'PRECONDITION: must run as postgres. Nothing was changed.'; end if;
end $pre$;

create table app_audit.user_role_dedupe_archive_20261009 (
  user_role_id bigint primary key,
  row_data     jsonb       not null,
  keeper_id    bigint      not null,
  archived_at  timestamptz not null default now()
);
alter table app_audit.user_role_dedupe_archive_20261009 enable row level security;
revoke all on app_audit.user_role_dedupe_archive_20261009 from public, anon, authenticated;

do $main$
declare
  v_keys_before bigint; v_keys_after bigint; v_eff_before text; v_eff_after text; v_removed bigint; v_groups bigint;
begin
  create temporary table _pairs on commit drop as select distinct auth_user_id, organization_id from admin.user_role where status;
  create temporary table _eff_before on commit drop as
    select p.auth_user_id, p.organization_id, e.interface_id, e.privilege_id from _pairs p cross join lateral admin.fn_effective_interface_privileges(p.auth_user_id, p.organization_id) e;
  select md5(string_agg(auth_user_id || ':' || organization_id || ':' || interface_id || ':' || privilege_id, ',' order by auth_user_id, organization_id, interface_id, privilege_id)) into v_eff_before from _eff_before;
  select count(*) into v_keys_before from (select distinct auth_user_id, organization_id, role_id, application_id, module_id, interface_id from admin.user_role where status) k;

  create temporary table _surplus on commit drop as
    select user_role_id, keeper from (
      select user_role_id, first_value(user_role_id) over w as keeper, row_number() over w as rn
        from admin.user_role where status
      window w as (partition by auth_user_id, organization_id, role_id, application_id, module_id, interface_id order by created_at, user_role_id)
    ) x where rn > 1;
  select count(*) into v_removed from _surplus;
  select count(*) into v_groups from (select 1 from admin.user_role where status group by auth_user_id, organization_id, role_id, application_id, module_id, interface_id having count(*) > 1) g;

  insert into app_audit.user_role_dedupe_archive_20261009 (user_role_id, row_data, keeper_id)
    select ur.user_role_id, to_jsonb(ur), s.keeper from admin.user_role ur join _surplus s using (user_role_id);

  update admin.user_role ur set status = false, deactivated_at = now(), updated_at = now() from _surplus s where ur.user_role_id = s.user_role_id;

  select count(*) into v_keys_after from (select distinct auth_user_id, organization_id, role_id, application_id, module_id, interface_id from admin.user_role where status) k;
  select md5(string_agg(p.auth_user_id || ':' || p.organization_id || ':' || e.interface_id || ':' || e.privilege_id, ',' order by p.auth_user_id, p.organization_id, e.interface_id, e.privilege_id)) into v_eff_after
    from _pairs p cross join lateral admin.fn_effective_interface_privileges(p.auth_user_id, p.organization_id) e;
  if v_keys_after <> v_keys_before then raise exception 'PROOF FAILED: distinct active keys changed (% -> %). Rolling back.', v_keys_before, v_keys_after; end if;
  if v_eff_after is distinct from v_eff_before then raise exception 'PROOF FAILED: effective interface privileges changed. Rolling back.'; end if;
  if exists (select 1 from admin.user_role where status group by auth_user_id, organization_id, role_id, application_id, module_id, interface_id having count(*) > 1) then raise exception 'PROOF FAILED: duplicates remain. Rolling back.'; end if;
  raise notice 'user_role dedupe: % groups, % surplus rows archived+deactivated; % distinct active keys and all effective privileges unchanged.', v_groups, v_removed, v_keys_after;
end $main$;

create unique index uq_user_role_active_assignment
  on admin.user_role (auth_user_id, organization_id, role_id, application_id, module_id, interface_id) where status;

notify pgrst, 'reload schema';
commit;
