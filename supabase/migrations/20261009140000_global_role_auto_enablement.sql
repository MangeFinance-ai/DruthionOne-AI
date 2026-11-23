-- Druthion One -- a GLOBAL role is enabled AUTOMATICALLY in every organization where its application is provisioned. No manual per-organization "Enable".
--   admin.fn_sync_global_role_enablement(p_role_id) -> integer: for an ACTIVE, org-assignable GLOBAL role (organization_id is null, application_id set), insert admin.organization_role (status true) for every
--     active organization where admin.fn_effective_organization_application(org, role.application_id) is true and NO row exists yet. It NEVER modifies an existing row (an administrator's disable stays). Returns rows inserted.
--     Every row it creates is logged in app_audit.global_role_enablement_log so the rollback removes exactly those.
--   Triggers: admin.role (insert / update of status, application_id, organization_id, org_assignable) -> sync that role; admin.organization_application (insert / update of status, when status is true) -> sync every
--     active org-assignable global role of that application.
--   Backfill once for every such role.
-- SCOPE NOTE: only roles marked org_assignable are auto-enabled. Platform-only global roles (ADMIN, HRADMIN, WFOADMIN, ADUSER) are NOT, because enabling those for every tenant would contradict their marker.
-- NOT changed: fn_effective_organization_application, RLS, fn_effective_interface_privileges. The sync function is internal: not executable by clients.
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_sync_global_role_enablement(bigint)') is not null then raise exception 'PRECONDITION: already applied. Nothing was changed.'; end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null then raise exception 'PRECONDITION: fn_effective_organization_application is missing. Nothing was changed.'; end if;
  if to_regclass('admin.organization_role') is null or to_regclass('app_audit.global_role_enablement_log') is not null then raise exception 'PRECONDITION: unexpected state. Nothing was changed.'; end if;
end $pre$;

create table app_audit.global_role_enablement_log (organization_role_id uuid primary key, organization_id bigint not null, role_id bigint not null, created_at timestamptz not null default now());
alter table app_audit.global_role_enablement_log enable row level security;
revoke all on app_audit.global_role_enablement_log from public, anon, authenticated;

create function admin.fn_sync_global_role_enablement(p_role_id bigint)
returns integer language plpgsql security definer set search_path = admin, pg_temp as $$
declare v_role admin.role%rowtype; v_n integer := 0;
begin
  select * into v_role from admin.role where role_id = p_role_id;
  if not found or v_role.organization_id is not null or not v_role.status or not v_role.org_assignable or v_role.application_id is null then return 0; end if;
  perform pg_advisory_xact_lock(hashtextextended('organization_role_sync_' || p_role_id::text, 0));
  with ins as (
    insert into admin.organization_role (organization_id, role_id, status)
    select o.organization_id, v_role.role_id, true from admin.organization o
     where o.status and admin.fn_effective_organization_application(o.organization_id, v_role.application_id)
       and not exists (select 1 from admin.organization_role x where x.organization_id = o.organization_id and x.role_id = v_role.role_id)
    returning organization_role_id, organization_id, role_id
  ), logged as (
    insert into app_audit.global_role_enablement_log (organization_role_id, organization_id, role_id) select organization_role_id, organization_id, role_id from ins returning 1
  )
  select count(*) into v_n from logged;
  return v_n;
end $$;
revoke all on function admin.fn_sync_global_role_enablement(bigint) from public, anon, authenticated;

create function admin.fn_trg_sync_global_role() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin perform admin.fn_sync_global_role_enablement(new.role_id); return null; end $$;
revoke all on function admin.fn_trg_sync_global_role() from public, anon, authenticated;
create trigger trg_sync_global_role_enablement after insert or update of status, application_id, organization_id, org_assignable on admin.role
  for each row execute function admin.fn_trg_sync_global_role();

create function admin.fn_trg_sync_global_roles_for_application() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
declare r record;
begin
  for r in select role_id from admin.role where organization_id is null and status and org_assignable and application_id = new.application_id loop
    perform admin.fn_sync_global_role_enablement(r.role_id);
  end loop;
  return null;
end $$;
revoke all on function admin.fn_trg_sync_global_roles_for_application() from public, anon, authenticated;
create trigger trg_sync_global_roles_on_org_application after insert or update of status on admin.organization_application
  for each row when (new.status) execute function admin.fn_trg_sync_global_roles_for_application();

do $backfill$
declare r record; v_total integer := 0; v_n integer;
begin
  for r in select role_id, role_code from admin.role where organization_id is null and status and org_assignable and application_id is not null order by role_id loop
    v_n := admin.fn_sync_global_role_enablement(r.role_id); v_total := v_total + v_n;
    raise notice 'backfill % : % organization(s) enabled', r.role_code, v_n;
  end loop;
  raise notice 'backfill total: % organization_role row(s) inserted', v_total;
end $backfill$;

do $post$ declare v_gap text; begin
  select string_agg(r.role_code || '@' || o.organization_id, ', ') into v_gap from admin.role r join admin.organization o on o.status
   where r.organization_id is null and r.status and r.org_assignable and r.application_id is not null and admin.fn_effective_organization_application(o.organization_id, r.application_id)
     and not exists (select 1 from admin.organization_role x where x.organization_id = o.organization_id and x.role_id = r.role_id);
  if v_gap is not null then raise exception 'POSTCHECK: roles still not enabled where their application is provisioned: %. Rolling back.', v_gap; end if;
  if (select count(*) from pg_trigger where tgname in ('trg_sync_global_role_enablement','trg_sync_global_roles_on_org_application') and not tgisinternal) <> 2 then raise exception 'POSTCHECK: triggers missing. Rolling back.'; end if;
  if has_function_privilege('authenticated', 'admin.fn_sync_global_role_enablement(bigint)', 'execute') or has_function_privilege('anon', 'admin.fn_sync_global_role_enablement(bigint)', 'execute') then raise exception 'POSTCHECK: the sync function must not be client-callable. Rolling back.'; end if;
end $post$;
notify pgrst, 'reload schema';
commit;
