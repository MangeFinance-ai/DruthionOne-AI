-- Druthion One -- STAGE 1b of the admin.app_user decommissioning.
--
-- This migration performs two owner-approved, inseparable data changes:
--   1. delete the six temporary test identities below, by EXACT Auth UUID; and
--   2. move the retained Havi Sharma identity from obsolete MFINADMIN to MFIN_ADMIN.
--
-- Nothing here disables triggers, foreign keys or RLS. Every application-owned row
-- removed by this file is archived first. Any unclassified reference to one of the
-- temporary identities aborts the transaction and names the table/column involved.
-- Shared organizations, applications, roles, modules, interfaces, privileges and
-- role-interface grants are never deleted.
--
-- The six approved temporary Auth UUIDs (legacy app_user 9..14) are:
--   4677a9c9-2fea-4b17-8962-380673510b2c  Apple Admin
--   68b71d6f-ea21-462d-afbb-29cbb53b29a1  Tejasri Mulabachala
--   54eaa4a4-5c55-41ea-b2ca-fd78d6b9936b  Harry Potter
--   a8346690-3a46-42c6-8517-1d77b55b1ec7  Spider Man
--   3b7d53c5-3ba0-4a20-a9fc-88e4c54610a1  Wanda Witch
--   8c488b67-dd83-407f-8edd-8a1434ae19c5  Bruce Lee
--
-- The retained account is resolved only by Auth UUID:
--   4da4deab-33ef-4a16-8107-aefe569ea5a4  Havi Sharma
--
-- The rollback recreates non-login Auth placeholders (no password hash, token or
-- Auth identity can be recovered), restores every archived application-owned row,
-- restores the old role assignment/configuration, and bans the placeholder Auth
-- accounts until an operator deliberately resets their credentials.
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

create temporary table _cleanup_target (
  auth_user_id uuid primary key,
  legacy_user_id bigint not null unique
) on commit drop;

insert into _cleanup_target (auth_user_id, legacy_user_id) values
  ('4677a9c9-2fea-4b17-8962-380673510b2c', 9),
  ('68b71d6f-ea21-462d-afbb-29cbb53b29a1', 10),
  ('54eaa4a4-5c55-41ea-b2ca-fd78d6b9936b', 11),
  ('a8346690-3a46-42c6-8517-1d77b55b1ec7', 12),
  ('3b7d53c5-3ba0-4a20-a9fc-88e4c54610a1', 13),
  ('8c488b67-dd83-407f-8edd-8a1434ae19c5', 14);

-- These are the only application-owned rows that belong to a temporary identity.
-- Every other FK column is an actor/subject ambiguity and therefore blocks cleanup.
create temporary table _cleanup_subject (
  table_oid oid primary key,
  table_name text not null unique,
  auth_column name not null,
  legacy_column name not null
) on commit drop;

insert into _cleanup_subject values
  ('admin.user_role'::regclass, 'admin.user_role', 'auth_user_id', 'user_id'),
  ('admin.user_organization'::regclass, 'admin.user_organization', 'auth_user_id', 'user_id'),
  ('admin.user_context'::regclass, 'admin.user_context', 'auth_user_id', 'user_id'),
  ('admin.user_activation_event'::regclass, 'admin.user_activation_event', 'auth_user_id', 'app_user_id'),
  ('admin.user_invitation'::regclass, 'admin.user_invitation', 'auth_user_id', 'app_user_id'),
  ('app_audit.user_login_session'::regclass, 'app_audit.user_login_session', 'auth_user_id', 'app_user_id');

create temporary table _shared_definition_count_before (
  definition text primary key,
  row_count bigint not null
) on commit drop;

insert into _shared_definition_count_before values
  ('organization', (select count(*) from admin.organization)),
  ('application', (select count(*) from admin.application)),
  ('role', (select count(*) from admin.role)),
  ('application_interface', (select count(*) from admin.application_interface)),
  ('application_module', (select count(*) from admin.application_module)),
  ('privilege', (select count(*) from admin.privilege)),
  ('role_interface_privilege', (select count(*) from admin.role_interface_privilege));

do $preflight$
declare
  v_admin uuid;
  v_live_targets integer;
  v_archived_targets integer;
  v_targets uuid[];
  v_legacy bigint[];
  v_bad text;
  v_n bigint;
  v_retained constant uuid := '4da4deab-33ef-4a16-8107-aefe569ea5a4';
  v_old_role bigint;
  v_new_role bigint;
  v_org bigint;
  r record;
begin
  select array_agg(auth_user_id order by legacy_user_id), array_agg(legacy_user_id order by legacy_user_id)
    into v_targets, v_legacy from _cleanup_target;

  select count(*) into v_n from auth.users
  where lower(email::text) = 'admin@druthion.com' and deleted_at is null;
  if v_n <> 1 then
    raise exception 'Expected exactly one active administrator Auth account (admin@druthion.com), found %. Nothing was changed.', v_n;
  end if;
  select id into v_admin from auth.users
  where lower(email::text) = 'admin@druthion.com' and deleted_at is null;
  if v_admin = any (v_targets) then
    raise exception 'A cleanup target is the administrator. Nothing was changed.';
  end if;

  select count(*) into v_live_targets from auth.users where id = any (v_targets);
  select count(*) into v_archived_targets
  from app_audit.cutover_deleted_row_archive
  where migration = '20261007102000' and table_name = 'auth.users'
    and row_data ->> '__cutover_reason' = 'temporary_identity';
  if v_live_targets not in (0, 6) then
    raise exception 'Expected all six temporary Auth identities or none on an idempotent re-run; found %. Nothing was changed.', v_live_targets;
  end if;
  if v_live_targets = 0 and v_archived_targets <> 6 then
    raise exception 'The temporary Auth identities are absent without the six-row cleanup archive. Nothing was changed.';
  end if;
  if v_live_targets = 6 and exists (
    select 1 from _cleanup_target t
    left join admin.app_user au on au.auth_user_id = t.auth_user_id
    where au.user_id is distinct from t.legacy_user_id
  ) then
    raise exception 'A temporary Auth UUID does not map to its approved legacy app_user id 9..14. Nothing was changed.';
  end if;
  if exists (
    select 1 from admin.app_user au
    join _cleanup_target t on t.legacy_user_id = au.user_id
    where au.auth_user_id is distinct from t.auth_user_id
  ) then
    raise exception 'A legacy app_user id 9..14 maps to an unexpected Auth UUID. Nothing was changed.';
  end if;
  if exists (select 1 from wfo.wfo_employee e where e.auth_user_id = any (v_targets)) then
    raise exception 'A cleanup target has a wfo_employee record and is therefore retained. Nothing was changed.';
  end if;
  if exists (
    select 1 from admin.user_role ur
    join admin.role ro on ro.role_id = ur.role_id
    where ur.auth_user_id = any (v_targets) and ur.status
      and ro.role_code = 'ADMIN' and ro.organization_id is null
  ) then
    raise exception 'A cleanup target holds the global ADMIN role. Nothing was changed.';
  end if;

  -- Any FK reference outside the six declared subject columns is ambiguous. The
  -- dynamic query uses a typed bind parameter; there is deliberately no empty
  -- USING clause and no array-unpacking placeholder.
  for r in
    select c.conrelid, c.conrelid::regclass::text as table_name,
           a.attname::text as column_name, c.confrelid
    from pg_constraint c
    join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
    where c.contype = 'f'
      and cardinality(c.conkey) = 1
      and c.confrelid in ('auth.users'::regclass, 'admin.app_user'::regclass)
      and c.conrelid::regclass::text not like 'auth.%'
  loop
    if exists (
      select 1 from _cleanup_subject s
      where s.table_oid = r.conrelid
        and r.column_name in (s.auth_column::text, s.legacy_column::text)
    ) or (r.table_name = 'admin.app_user' and r.column_name = 'auth_user_id') then
      continue;
    end if;

    if r.confrelid = 'auth.users'::regclass then
      execute format('select count(*) from %s where %I = any ($1)', r.table_name, r.column_name)
        into v_n using v_targets;
    else
      execute format('select count(*) from %s where %I = any ($1)', r.table_name, r.column_name)
        into v_n using v_legacy;
    end if;
    if v_n > 0 then
      v_bad := concat_ws('; ', v_bad, format('%s.%I (%s rows)', r.table_name, r.column_name, v_n));
    end if;
  end loop;
  if v_bad is not null then
    raise exception 'Other application records reference a cleanup target and need an explicit decision: %. Nothing was changed.', v_bad;
  end if;

  -- Retained-account and role identity: exact Auth UUID, never name/email/legacy id.
  if not exists (select 1 from auth.users where id = v_retained and deleted_at is null) then
    raise exception 'The retained Havi Sharma Auth UUID was not found. Nothing was changed.';
  end if;
  if (select count(*) from admin.role where role_code = 'MFINADMIN') <> 1
     or (select count(*) from admin.role where role_code = 'MFIN_ADMIN') <> 1 then
    raise exception 'Expected exactly one MFINADMIN and one MFIN_ADMIN role. Nothing was changed.';
  end if;
  select role_id into v_old_role from admin.role where role_code = 'MFINADMIN';
  select role_id into v_new_role from admin.role where role_code = 'MFIN_ADMIN';
  select min(organization_id) into v_org
  from admin.user_role where auth_user_id = v_retained and role_id in (v_old_role, v_new_role) and status;
  if v_org is null then
    raise exception 'The retained account has neither the source nor target MFIN administrator assignment. Nothing was changed.';
  end if;
  if exists (
    select 1 from admin.user_role
    where auth_user_id = v_retained and role_id in (v_old_role, v_new_role) and status
      and organization_id <> v_org
  ) then
    raise exception 'The retained account has MFIN administrator assignments in multiple organizations. Nothing was changed.';
  end if;

  -- Application ownership, organization scope and publication must agree.
  if not exists (
    select 1 from admin.role oldr
    join admin.role newr on newr.role_id = v_new_role
    join admin.application a on a.application_id = oldr.application_id
    where oldr.role_id = v_old_role
      and a.application_code = 'MFIN' and a.status
      and newr.application_id = oldr.application_id
      and oldr.organization_id = v_org
      and newr.organization_id is null
      and newr.status and newr.org_assignable
  ) then
    raise exception 'MFINADMIN and MFIN_ADMIN do not have the required MFIN ownership/scope/status relationship. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.role_application where role_id = v_new_role and application_id = (select application_id from admin.role where role_id = v_new_role) and status)
     or not exists (select 1 from admin.organization_role where role_id = v_new_role and organization_id = v_org and status) then
    raise exception 'MFIN_ADMIN is not enabled for the retained account organization/application. Nothing was changed.';
  end if;

  -- The two role definitions must produce exactly the same 41 grants, including
  -- privilege, application, module and interface relationships.
  if (select count(*) from admin.role_interface_privilege where role_id = v_old_role and status and effect = 'ALLOW') <> 41
     or (select count(*) from admin.role_interface_privilege where role_id = v_new_role and status and effect = 'ALLOW') <> 41
     or exists (
       (select rip.interface_id, rip.privilege_id, rip.effect, ai.application_id, ai.module_id
        from admin.role_interface_privilege rip
        join admin.application_interface ai on ai.interface_id = rip.interface_id
        where rip.role_id = v_old_role and rip.status
        except
        select rip.interface_id, rip.privilege_id, rip.effect, ai.application_id, ai.module_id
        from admin.role_interface_privilege rip
        join admin.application_interface ai on ai.interface_id = rip.interface_id
        where rip.role_id = v_new_role and rip.status)
       union all
       (select rip.interface_id, rip.privilege_id, rip.effect, ai.application_id, ai.module_id
        from admin.role_interface_privilege rip
        join admin.application_interface ai on ai.interface_id = rip.interface_id
        where rip.role_id = v_new_role and rip.status
        except
        select rip.interface_id, rip.privilege_id, rip.effect, ai.application_id, ai.module_id
        from admin.role_interface_privilege rip
        join admin.application_interface ai on ai.interface_id = rip.interface_id
        where rip.role_id = v_old_role and rip.status)
     ) then
    raise exception 'MFINADMIN and MFIN_ADMIN are not grant-equivalent at 41 grants. Nothing was changed.';
  end if;

  -- Initial state: exactly 41 old rows and no target rows. Idempotent state:
  -- exactly 41 target rows, no old rows, with both archives present.
  if (select count(*) from admin.user_role where auth_user_id = v_retained and role_id = v_old_role and status) = 41 then
    if (select count(*) from admin.user_role where auth_user_id = v_retained and role_id = v_new_role and status) <> 0
       or not (select status from admin.role where role_id = v_old_role) then
      raise exception 'The retained account has a partial MFIN role migration. Nothing was changed.';
    end if;
  elsif (select count(*) from admin.user_role where auth_user_id = v_retained and role_id = v_old_role and status) = 0 then
    if (select count(*) from admin.user_role where auth_user_id = v_retained and role_id = v_new_role and status) <> 41
       or (select status from admin.role where role_id = v_old_role)
       or (select count(*) from app_audit.cutover_deleted_row_archive where migration = '20261007102000' and table_name = 'admin.user_role:mfin_admin_replacement') <> 41 then
      raise exception 'The retained account is not in the archived, converged MFIN role state. Nothing was changed.';
    end if;
  else
    raise exception 'The retained account does not have exactly 41 or zero active MFINADMIN assignments. Nothing was changed.';
  end if;
  if exists (
    select 1 from admin.user_role ur
    where ur.role_id = v_old_role and ur.status
      and ur.auth_user_id <> v_retained
      and not exists (select 1 from _cleanup_target t where t.auth_user_id = ur.auth_user_id)
  ) then
    raise exception 'An unapproved active identity still holds MFINADMIN. Nothing was changed.';
  end if;

  -- No runtime object or application default may depend on the obsolete code.
  select string_agg(p.oid::regprocedure::text, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where p.prokind in ('f', 'p')
    and n.nspname in ('admin', 'wfo', 'mfin', 'app_audit', 'public')
    and p.oid <> coalesce(to_regprocedure('admin.fn_block_obsolete_mfinadmin_assignment()'), 0::oid)
    and position('MFINADMIN' in pg_get_functiondef(p.oid)) > 0;
  if v_bad is not null
     or exists (select 1 from pg_views where schemaname in ('admin', 'wfo', 'mfin', 'app_audit', 'public') and position('MFINADMIN' in definition) > 0)
     or exists (select 1 from pg_policies where coalesce(qual, '') || coalesce(with_check, '') like '%MFINADMIN%')
     or exists (select 1 from admin.application where default_admin_role_code = 'MFINADMIN') then
    raise exception 'MFINADMIN still has a runtime configuration reference (%). Nothing was changed.', coalesce(v_bad, 'view/policy/application default');
  end if;
end $preflight$;

-- Snapshot the retained principal's complete effective grant set before any role
-- change. The same query is repeated after convergence and compared both ways.
create temporary table _retained_effective_before on commit drop as
select distinct ur.organization_id, ur.application_id, ur.module_id, ur.interface_id,
       rip.privilege_id, rip.effect
from admin.user_role ur
join admin.role ro on ro.role_id = ur.role_id and ro.status
join admin.role_application ra on ra.role_id = ro.role_id and ra.application_id = ur.application_id and ra.status
join admin.organization_role oro on oro.role_id = ro.role_id and oro.organization_id = ur.organization_id and oro.status
join admin.role_interface_privilege rip on rip.role_id = ro.role_id and rip.interface_id = ur.interface_id and rip.status
join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.application_id = ur.application_id and ai.module_id = ur.module_id and ai.status
join admin.application_module am on am.module_id = ur.module_id and am.application_id = ur.application_id and am.status
where ur.auth_user_id = '4da4deab-33ef-4a16-8107-aefe569ea5a4'
  and ur.status;

do $cleanup_and_converge$
declare
  v_targets uuid[];
  v_legacy bigint[];
  v_retained constant uuid := '4da4deab-33ef-4a16-8107-aefe569ea5a4';
  v_old_role bigint;
  v_new_role bigint;
  v_n bigint;
  v_total bigint := 0;
  r record;
begin
  select array_agg(auth_user_id order by legacy_user_id), array_agg(legacy_user_id order by legacy_user_id)
    into v_targets, v_legacy from _cleanup_target;
  select role_id into v_old_role from admin.role where role_code = 'MFINADMIN';
  select role_id into v_new_role from admin.role where role_code = 'MFIN_ADMIN';

  -- Archive and explicitly delete every declared subject row. Trigger behavior is
  -- preserved; user_role is removed before membership cleanup fires.
  for r in select * from _cleanup_subject order by case table_name
      when 'admin.user_role' then 1 when 'admin.user_context' then 2
      when 'admin.user_activation_event' then 3 when 'admin.user_invitation' then 4
      when 'app_audit.user_login_session' then 5 when 'admin.user_organization' then 6 end
  loop
    execute format(
      'insert into app_audit.cutover_deleted_row_archive (migration, table_name, row_data)
       select %L, %L, to_jsonb(t) || jsonb_build_object(''__cutover_reason'', ''temporary_identity'')
       from %s t
       where (%I = any ($1) or %I = any ($2))
         and not exists (
           select 1 from app_audit.cutover_deleted_row_archive a
           where a.migration = %L and a.table_name = %L
             and a.row_data - ''__cutover_reason'' = to_jsonb(t))',
      '20261007102000', r.table_name, r.table_name, r.auth_column, r.legacy_column,
      '20261007102000', r.table_name)
      using v_targets, v_legacy;
    execute format('delete from %s where %I = any ($1) or %I = any ($2)', r.table_name, r.auth_column, r.legacy_column)
      using v_targets, v_legacy;
    get diagnostics v_n = row_count;
    v_total := v_total + v_n;
  end loop;

  insert into app_audit.cutover_deleted_row_archive (migration, table_name, row_data)
  select '20261007102000', 'admin.app_user',
         to_jsonb(au) || jsonb_build_object('__cutover_reason', 'temporary_identity')
  from admin.app_user au where au.auth_user_id = any (v_targets)
    and not exists (
      select 1 from app_audit.cutover_deleted_row_archive a
      where a.migration = '20261007102000' and a.table_name = 'admin.app_user'
        and a.row_data ->> 'auth_user_id' = au.auth_user_id::text);
  delete from admin.app_user where auth_user_id = any (v_targets);
  get diagnostics v_n = row_count;
  if v_n not in (0, 6) then raise exception 'Expected to delete six or zero app_user rows, deleted %.', v_n; end if;

  -- No password hash, confirmation/recovery token, refresh token or session is
  -- copied into the application archive.
  insert into app_audit.cutover_deleted_row_archive (migration, table_name, row_data)
  select '20261007102000', 'auth.users', jsonb_build_object(
           '__cutover_reason', 'temporary_identity',
           'id', u.id, 'instance_id', u.instance_id, 'aud', u.aud, 'role', u.role,
           'email', u.email, 'confirmed_at', u.confirmed_at,
           'email_confirmed_at', u.email_confirmed_at,
           'raw_app_meta_data', u.raw_app_meta_data, 'raw_user_meta_data', u.raw_user_meta_data,
           'is_super_admin', u.is_super_admin, 'created_at', u.created_at, 'updated_at', u.updated_at,
           'phone', u.phone, 'is_sso_user', u.is_sso_user, 'is_anonymous', u.is_anonymous)
  from auth.users u where u.id = any (v_targets)
    and not exists (
      select 1 from app_audit.cutover_deleted_row_archive a
      where a.migration = '20261007102000' and a.table_name = 'auth.users'
        and a.row_data ->> 'id' = u.id::text);
  delete from auth.users where id = any (v_targets);
  get diagnostics v_n = row_count;
  if v_n not in (0, 6) then raise exception 'Expected to delete six or zero Auth users, deleted %.', v_n; end if;

  -- Insert MFIN_ADMIN first. Every source row is copied by exact retained Auth
  -- UUID and validated by the normal assignment trigger.
  if exists (select 1 from admin.user_role where auth_user_id = v_retained and role_id = v_old_role and status) then
    insert into admin.user_role (
      user_id, auth_user_id, role_id, organization_id, application_id, module_id,
      interface_id, status, assigned_by, assigned_by_auth_user_id, assigned_at,
      activated_at, deactivated_at
    )
    select ur.user_id, ur.auth_user_id, v_new_role, ur.organization_id, ur.application_id, ur.module_id,
           ur.interface_id, true, ur.assigned_by, ur.assigned_by_auth_user_id, now(), now(), null
    from admin.user_role ur
    where ur.auth_user_id = v_retained and ur.role_id = v_old_role and ur.status
      and not exists (
        select 1 from admin.user_role x
        where x.auth_user_id = ur.auth_user_id and x.organization_id = ur.organization_id
          and x.role_id = v_new_role and x.application_id = ur.application_id
          and x.module_id = ur.module_id and x.interface_id = ur.interface_id and x.status);

    if (select count(*) from admin.user_role where auth_user_id = v_retained and role_id = v_new_role and status) <> 41 then
      raise exception 'MFIN_ADMIN replacement did not materialize exactly 41 active assignments.';
    end if;

    insert into app_audit.cutover_deleted_row_archive (migration, table_name, row_data)
    select '20261007102000', 'admin.user_role:mfin_admin_replacement',
           to_jsonb(ur) || jsonb_build_object('__cutover_reason', 'retained_role_replacement')
    from admin.user_role ur
    where ur.auth_user_id = v_retained and ur.role_id = v_new_role and ur.status;

    insert into app_audit.cutover_deleted_row_archive (migration, table_name, row_data)
    select '20261007102000', 'admin.user_role',
           to_jsonb(ur) || jsonb_build_object('__cutover_reason', 'retained_mfinadmin_assignment')
    from admin.user_role ur
    where ur.auth_user_id = v_retained and ur.role_id = v_old_role and ur.status;

    -- The replacement is already effective; only now remove the old assignment.
    delete from admin.user_role
    where auth_user_id = v_retained and role_id = v_old_role and status;
    get diagnostics v_n = row_count;
    if v_n <> 41 then raise exception 'Expected to archive/remove 41 retained MFINADMIN rows, removed %.', v_n; end if;
  end if;

  -- Preserve the role row and its historical grant matrix; deactivate only the
  -- role and its publication/organization enablement. No definition is deleted.
  insert into app_audit.cutover_deleted_row_archive (migration, table_name, row_data)
  select '20261007102000', 'admin.role:mfinadmin_state', to_jsonb(ro)
  from admin.role ro where ro.role_id = v_old_role
    and not exists (select 1 from app_audit.cutover_deleted_row_archive where migration = '20261007102000' and table_name = 'admin.role:mfinadmin_state');
  insert into app_audit.cutover_deleted_row_archive (migration, table_name, row_data)
  select '20261007102000', 'admin.role_application:mfinadmin_state', to_jsonb(ra)
  from admin.role_application ra where ra.role_id = v_old_role
    and not exists (
      select 1 from app_audit.cutover_deleted_row_archive a
      where a.migration = '20261007102000' and a.table_name = 'admin.role_application:mfinadmin_state'
        and a.row_data ->> 'role_application_id' = ra.role_application_id::text);
  insert into app_audit.cutover_deleted_row_archive (migration, table_name, row_data)
  select '20261007102000', 'admin.organization_role:mfinadmin_state', to_jsonb(oro)
  from admin.organization_role oro where oro.role_id = v_old_role
    and not exists (
      select 1 from app_audit.cutover_deleted_row_archive a
      where a.migration = '20261007102000' and a.table_name = 'admin.organization_role:mfinadmin_state'
        and a.row_data ->> 'organization_role_id' = oro.organization_role_id::text);

  update admin.organization_role set status = false, updated_at = now() where role_id = v_old_role and status;
  update admin.role_application set status = false, updated_at = now() where role_id = v_old_role and status;
  update admin.role set status = false, org_assignable = false, updated_at = now() where role_id = v_old_role and status;

  raise notice 'Archived and removed % temporary dependent rows; converged retained Auth UUID % to MFIN_ADMIN.', v_total, v_retained;
end $cleanup_and_converge$;

create or replace function admin.fn_block_obsolete_mfinadmin_assignment()
returns trigger
language plpgsql
set search_path = admin, pg_temp
as $fn$
begin
  if new.status and exists (
    select 1 from admin.role ro
    where ro.role_id = new.role_id and ro.role_code = 'MFINADMIN'
  ) then
    raise exception 'MFINADMIN is retired and cannot receive new active assignments; use MFIN_ADMIN.';
  end if;
  return new;
end;
$fn$;
revoke all on function admin.fn_block_obsolete_mfinadmin_assignment() from public, anon, authenticated;

drop trigger if exists trg_block_obsolete_mfinadmin_assignment on admin.user_role;
create trigger trg_block_obsolete_mfinadmin_assignment
before insert or update of role_id, status on admin.user_role
for each row execute function admin.fn_block_obsolete_mfinadmin_assignment();

create temporary table _retained_effective_after on commit drop as
select distinct ur.organization_id, ur.application_id, ur.module_id, ur.interface_id,
       rip.privilege_id, rip.effect
from admin.user_role ur
join admin.role ro on ro.role_id = ur.role_id and ro.status
join admin.role_application ra on ra.role_id = ro.role_id and ra.application_id = ur.application_id and ra.status
join admin.organization_role oro on oro.role_id = ro.role_id and oro.organization_id = ur.organization_id and oro.status
join admin.role_interface_privilege rip on rip.role_id = ro.role_id and rip.interface_id = ur.interface_id and rip.status
join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.application_id = ur.application_id and ai.module_id = ur.module_id and ai.status
join admin.application_module am on am.module_id = ur.module_id and am.application_id = ur.application_id and am.status
where ur.auth_user_id = '4da4deab-33ef-4a16-8107-aefe569ea5a4'
  and ur.status;

do $postcheck$
declare
  v_targets uuid[];
  v_admin uuid;
  v_old_role bigint;
  v_new_role bigint;
  v_bad text;
  r record;
begin
  select array_agg(auth_user_id order by legacy_user_id) into v_targets from _cleanup_target;
  select id into v_admin from auth.users where lower(email::text) = 'admin@druthion.com' and deleted_at is null;
  select role_id into v_old_role from admin.role where role_code = 'MFINADMIN';
  select role_id into v_new_role from admin.role where role_code = 'MFIN_ADMIN';

  if (select count(*) from app_audit.cutover_deleted_row_archive where migration = '20261007102000' and table_name = 'auth.users' and row_data ->> '__cutover_reason' = 'temporary_identity') <> 6
     or (select count(*) from app_audit.cutover_deleted_row_archive where migration = '20261007102000' and table_name = 'admin.app_user' and row_data ->> '__cutover_reason' = 'temporary_identity') <> 6 then
    raise exception 'The cleanup archive does not contain all six exact temporary identities.';
  end if;
  if exists (select 1 from auth.users where id = any (v_targets))
     or exists (select 1 from admin.app_user where auth_user_id = any (v_targets))
     or exists (select 1 from admin.user_role where auth_user_id = any (v_targets))
     or exists (select 1 from admin.user_organization where auth_user_id = any (v_targets))
     or exists (select 1 from wfo.wfo_employee where auth_user_id = any (v_targets)) then
    raise exception 'A temporary identity or dependent row remains after cleanup.';
  end if;
  if v_admin is null or v_admin = any (v_targets) then
    raise exception 'The administrator was not preserved.';
  end if;
  if exists (select 1 from admin.user_role where role_id = v_old_role and status)
     or (select status from admin.role where role_id = v_old_role)
     or exists (select 1 from admin.organization_role where role_id = v_old_role and status)
     or exists (select 1 from admin.role_application where role_id = v_old_role and status) then
    raise exception 'MFINADMIN still has an active holder or active publication.';
  end if;
  if (select count(*) from admin.user_role where auth_user_id = '4da4deab-33ef-4a16-8107-aefe569ea5a4' and role_id = v_new_role and status) <> 41 then
    raise exception 'The retained account does not hold exactly 41 active MFIN_ADMIN assignments.';
  end if;
  if (select count(*) from _retained_effective_before) <> 41
     or (select count(*) from _retained_effective_after) <> 41
     or exists ((select * from _retained_effective_before except select * from _retained_effective_after)
                union all
                (select * from _retained_effective_after except select * from _retained_effective_before)) then
    raise exception 'The retained account effective-grant set changed during MFIN role convergence.';
  end if;

  for r in
    select * from (values
      ('organization', (select count(*) from admin.organization)),
      ('application', (select count(*) from admin.application)),
      ('role', (select count(*) from admin.role)),
      ('application_interface', (select count(*) from admin.application_interface)),
      ('application_module', (select count(*) from admin.application_module)),
      ('privilege', (select count(*) from admin.privilege)),
      ('role_interface_privilege', (select count(*) from admin.role_interface_privilege))
    ) x(definition, row_count)
  loop
    if r.row_count <> (select b.row_count from _shared_definition_count_before b where b.definition = r.definition) then
      v_bad := concat_ws(', ', v_bad, r.definition);
    end if;
  end loop;
  if v_bad is not null then
    raise exception 'A shared definition count changed: %.', v_bad;
  end if;

  insert into app_audit.cutover_deleted_row_archive (migration, table_name, row_data)
  select '20261007102000', 'verification.20261007102000', jsonb_build_object(
    'temporary_auth_user_ids', (select jsonb_agg(auth_user_id order by legacy_user_id) from _cleanup_target),
    'temporary_legacy_user_ids', (select jsonb_agg(legacy_user_id order by legacy_user_id) from _cleanup_target),
    'administrator_auth_user_id', v_admin,
    'retained_auth_user_id', '4da4deab-33ef-4a16-8107-aefe569ea5a4'::uuid,
    'source_role', 'MFINADMIN', 'target_role', 'MFIN_ADMIN',
    'source_and_target_grants', 41,
    'effective_grants_before', (select count(*) from _retained_effective_before),
    'effective_grants_after', (select count(*) from _retained_effective_after),
    'effective_grants_identical', true,
    'mfinadmin_retired', true,
    'shared_definition_counts_unchanged', true,
    'temporary_dependent_rows', (
      select coalesce(jsonb_object_agg(table_name, n order by table_name), '{}'::jsonb)
      from (
        select table_name, count(*) n
        from app_audit.cutover_deleted_row_archive
        where migration = '20261007102000' and row_data ->> '__cutover_reason' = 'temporary_identity'
          and table_name not in ('auth.users', 'admin.app_user')
        group by table_name
      ) d)
  )
  where not exists (
    select 1 from app_audit.cutover_deleted_row_archive
    where migration = '20261007102000' and table_name = 'verification.20261007102000');
end $postcheck$;

commit;
notify pgrst, 'reload schema';
