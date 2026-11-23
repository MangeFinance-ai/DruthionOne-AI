-- Druthion One / MFIN
-- Adds the CRUD privilege matrix, branding/media path columns, an Impersonation
-- interface, and an append-only impersonation audit trail with scope-intersection
-- enforcement functions.
--
-- Schema: admin (all project tables live here, matched by supabase.schema('admin')
-- on the frontend). No `public`-schema objects are touched.
--
-- Idempotent: every statement guards itself (IF NOT EXISTS / WHERE NOT EXISTS / DO-block
-- existence checks) so this file can be re-run safely. Reversible: see the paired script at
-- supabase/rollbacks/20260904120000_add_impersonation_and_privilege_matrix_rollback.sql
--
-- This migration only adds objects and rows. It does not alter, delete, or rename any
-- existing table, column, row, or Auth user.

begin;

-- ============================================================================
-- 1. Requirement 1 — keep role_interface_privilege as the physical table name;
--    label it "Application Grants" for humans via a table comment. (The UI-facing
--    rename to "Application Grants" was made in the frontend directly — display
--    text only, no route/table/column/type name changed.)
-- ============================================================================
comment on table admin.role_interface_privilege is
  'Application Grants -- maps a role to an ALLOW/DENY privilege on an application interface. Physical table name preserved for compatibility; "Application Grants" is the display name used in the UI.';

-- ============================================================================
-- 2. Requirement 2 — ensure the CRUD privilege matrix exists.
--    FULL_ACCESS already exists (privilege_id = 2); only the four action
--    privileges are missing today. Insert only what's missing.
-- ============================================================================
insert into admin.privilege (privilege_code, privilege_name, privilege_description, status)
select v.code, v.name, v.description, true
from (values
  ('CREATE', 'Create', 'Grants the ability to create (INSERT) new records for the interface.'),
  ('READ',   'Read',   'Grants the ability to view (SELECT) records for the interface.'),
  ('UPDATE', 'Update', 'Grants the ability to modify (UPDATE) existing records for the interface.'),
  ('DELETE', 'Delete', 'Grants the ability to remove (DELETE) records for the interface.')
) as v(code, name, description)
where not exists (
  select 1 from admin.privilege p where p.privilege_code = v.code
);

comment on table admin.privilege is
  'Privilege catalog. CREATE/READ/UPDATE/DELETE map 1:1 to SQL INSERT/SELECT/UPDATE/DELETE; FULL_ACCESS is shorthand for all four combined and is expanded by admin.fn_effective_interface_privileges().';

-- privilege_code is used as a business key throughout the app (PrivilegeForm,
-- role_interface_privilege lookups). Add a uniqueness guarantee if one doesn't
-- already exist under any name.
do $$
begin
  if not exists (
    select 1
    from pg_index i
    join pg_class tc on tc.oid = i.indrelid
    join pg_namespace n on n.oid = tc.relnamespace
    where n.nspname = 'admin'
      and tc.relname = 'privilege'
      and i.indisunique
      and i.indnatts = 1
      and i.indkey[0] = (
        select a.attnum from pg_attribute a where a.attrelid = tc.oid and a.attname = 'privilege_code'
      )
  ) then
    alter table admin.privilege
      add constraint privilege_privilege_code_key unique (privilege_code);
  end if;
end $$;

-- ============================================================================
-- 3. Requirement 4/10 — role_interface_privilege should not allow duplicate
--    (role, interface, privilege) grant rows. Add the constraint only if no
--    existing rows would violate it (never mutate/delete existing data).
-- ============================================================================
do $$
begin
  if not exists (
    select 1 from pg_constraint where conname = 'role_interface_privilege_role_interface_privilege_key'
  ) then
    if not exists (
      select 1
      from admin.role_interface_privilege
      group by role_id, interface_id, privilege_id
      having count(*) > 1
    ) then
      alter table admin.role_interface_privilege
        add constraint role_interface_privilege_role_interface_privilege_key
        unique (role_id, interface_id, privilege_id);
    else
      raise notice 'Skipped unique constraint on role_interface_privilege(role_id, interface_id, privilege_id): duplicate rows already exist.';
    end if;
  end if;
end $$;

-- Supporting indexes for the hierarchy walk (user_role -> role_interface_privilege)
-- used by fn_effective_interface_privileges() below.
create index if not exists idx_user_role_user_org_status
  on admin.user_role (user_id, organization_id, status);

create index if not exists idx_role_interface_privilege_role_interface
  on admin.role_interface_privilege (role_id, interface_id, status, effect);

-- ============================================================================
-- 4. Requirement 5 — optional media-path + metadata columns, added only where
--    missing. Store object paths (not URLs, not bytes); resolve to a public or
--    signed URL at read time, same pattern as app_user.profile_image_path.
--    app_user already has profile_image_path/profile_image_updated_at -- skipped.
-- ============================================================================
alter table admin.application add column if not exists logo_path text;
alter table admin.application add column if not exists logo_updated_at timestamptz;
alter table admin.application add column if not exists watermark_path text;
alter table admin.application add column if not exists watermark_updated_at timestamptz;

alter table admin.country add column if not exists flag_image_path text;
alter table admin.country add column if not exists flag_image_updated_at timestamptz;

comment on column admin.application.logo_path is 'Supabase Storage object path in the application-logos bucket (not a URL, not binary data).';
comment on column admin.application.watermark_path is 'Supabase Storage object path in the application-watermarks bucket (not a URL, not binary data).';
comment on column admin.country.flag_image_path is 'Supabase Storage object path in the country-flags bucket (not a URL, not binary data).';

-- Backing buckets for the paths above. Public + read-only via CDN, matching the
-- existing organization-logos convention (branding assets, non-sensitive).
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
select b.id, b.id, true, 5242880, array['image/png','image/jpeg','image/webp','image/svg+xml']
from (values ('application-logos'), ('application-watermarks'), ('country-flags')) as b(id)
where not exists (select 1 from storage.buckets where id = b.id);

drop policy if exists "authenticated can manage druthion branding assets" on storage.objects;
create policy "authenticated can manage druthion branding assets"
  on storage.objects
  for all
  to authenticated
  using (bucket_id in ('application-logos', 'application-watermarks', 'country-flags'))
  with check (bucket_id in ('application-logos', 'application-watermarks', 'country-flags'));

-- ============================================================================
-- 5. Requirement 6 — add the Impersonation interface if missing. application_id
--    and module_id are resolved dynamically by code (ROOT / ADMIN), never
--    hardcoded, matching how every other admin interface row is scoped today.
-- ============================================================================
insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description, status)
select a.application_id, m.module_id, null, 'IMPERSONATION', 'Impersonation',
       'Start and audit administrator impersonation of another app user.', true
from admin.application a
join admin.application_module m
  on m.application_id = a.application_id and m.module_code = 'ADMIN'
where a.application_code = 'ROOT'
  and not exists (
    select 1 from admin.application_interface ai where ai.interface_code = 'IMPERSONATION'
  );

-- Grant the ADMIN role FULL_ACCESS on the new interface so the feature is
-- reachable immediately after this migration (same pattern as the other
-- platform-admin interfaces, all of which ADMIN already holds FULL_ACCESS on).
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'IMPERSONATION'
join admin.privilege p on p.privilege_code = 'FULL_ACCESS'
where r.role_code = 'ADMIN'
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.privilege_id = p.privilege_id
  );

-- ============================================================================
-- 6. Requirement 3/8 — a single source of truth for "what can this user do",
--    expanding FULL_ACCESS into the four CRUD privileges. Reused by the scope
--    intersection below and by the impersonation-start check.
-- ============================================================================
create or replace function admin.fn_effective_interface_privileges(
  p_user_id bigint,
  p_organization_id bigint
)
returns table (interface_id bigint, privilege_id bigint)
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  with granted as (
    select distinct ur.interface_id, rip.privilege_id
    from admin.user_role ur
    join admin.role_interface_privilege rip
      on rip.role_id = ur.role_id
     and rip.interface_id = ur.interface_id
     and rip.status = true
     and rip.effect = 'ALLOW'
    where ur.user_id = p_user_id
      and ur.organization_id = p_organization_id
      and ur.status = true
  )
  select g.interface_id, g.privilege_id
  from granted g
  join admin.privilege p on p.privilege_id = g.privilege_id
  where p.privilege_code <> 'FULL_ACCESS'
  union
  select g.interface_id, cp.privilege_id
  from granted g
  join admin.privilege p on p.privilege_id = g.privilege_id
  join admin.privilege cp on cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
  where p.privilege_code = 'FULL_ACCESS';
$$;

revoke all on function admin.fn_effective_interface_privileges(bigint, bigint) from public;
grant execute on function admin.fn_effective_interface_privileges(bigint, bigint) to authenticated;

-- Requirement 8 — the intersection of two users' effective access. This is the
-- ceiling an impersonation session may never exceed.
create or replace function admin.fn_impersonation_scope(
  p_admin_user_id bigint,
  p_target_user_id bigint,
  p_organization_id bigint
)
returns jsonb
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select coalesce(
    jsonb_agg(jsonb_build_object('interface_id', a.interface_id, 'privilege_id', a.privilege_id)),
    '[]'::jsonb
  )
  from admin.fn_effective_interface_privileges(p_admin_user_id, p_organization_id) a
  join admin.fn_effective_interface_privileges(p_target_user_id, p_organization_id) t
    on t.interface_id = a.interface_id and t.privilege_id = a.privilege_id;
$$;

revoke all on function admin.fn_impersonation_scope(bigint, bigint, bigint) from public;
grant execute on function admin.fn_impersonation_scope(bigint, bigint, bigint) to authenticated;

-- ============================================================================
-- 7. Requirement 7 — append-only impersonation audit table. Normalized FKs only
--    (no duplicated names). No direct client INSERT/UPDATE/DELETE: all writes
--    go through the SECURITY DEFINER functions below.
-- ============================================================================
create table if not exists app_audit.impersonation_audit (
  impersonation_audit_id bigint generated always as identity primary key,
  session_id uuid not null default gen_random_uuid(),
  initiator_user_id bigint not null references admin.app_user (user_id),
  target_user_id bigint not null references admin.app_user (user_id),
  organization_id bigint not null references admin.organization (organization_id),
  reason text not null,
  effective_scope jsonb not null default '[]'::jsonb,
  start_time timestamptz not null default now(),
  end_time timestamptz,
  outcome text not null default 'STARTED',
  created_at timestamptz not null default now(),
  constraint impersonation_audit_session_id_key unique (session_id),
  constraint impersonation_audit_outcome_check check (outcome in ('STARTED', 'ENDED', 'REVOKED', 'EXPIRED', 'ERROR')),
  constraint impersonation_audit_not_self check (initiator_user_id <> target_user_id),
  constraint impersonation_audit_end_after_start check (end_time is null or end_time >= start_time),
  constraint impersonation_audit_reason_not_blank check (length(btrim(reason)) > 0)
);

comment on table app_audit.impersonation_audit is
  'Append-only audit trail of admin impersonation sessions. Rows are created and closed only via fn_start_impersonation_session()/fn_end_impersonation_session(); no direct client writes.';

create index if not exists idx_impersonation_audit_initiator on app_audit.impersonation_audit (initiator_user_id);
create index if not exists idx_impersonation_audit_target on app_audit.impersonation_audit (target_user_id);
create index if not exists idx_impersonation_audit_organization on app_audit.impersonation_audit (organization_id);
create index if not exists idx_impersonation_audit_start_time on app_audit.impersonation_audit (start_time desc);

alter table app_audit.impersonation_audit enable row level security;

-- Read access: the two participants, or anyone currently granted the
-- Impersonation interface within that session's organization (compliance/oversight).
drop policy if exists impersonation_audit_select on app_audit.impersonation_audit;
create policy impersonation_audit_select
  on app_audit.impersonation_audit
  for select
  to authenticated
  using (
    exists (
      select 1 from admin.app_user au
      where au.auth_user_id = auth.uid()
        and au.user_id in (impersonation_audit.initiator_user_id, impersonation_audit.target_user_id)
    )
    or exists (
      select 1
      from admin.app_user au
      join admin.fn_effective_interface_privileges(au.user_id, impersonation_audit.organization_id) fp on true
      join admin.application_interface ai on ai.interface_id = fp.interface_id
      where au.auth_user_id = auth.uid() and ai.interface_code = 'IMPERSONATION'
    )
  );

-- No insert/update/delete policies: with RLS enabled and no such policy,
-- PostgREST/anon/authenticated writes are denied by default. All writes happen
-- inside the SECURITY DEFINER functions below, which run with elevated rights.

-- ============================================================================
-- 8. Requirement 6/7/8 — the only sanctioned way to open or close a session.
--    Enforces: caller is an active app_user, caller holds the Impersonation
--    grant in the target organization, target belongs to that organization,
--    and records the admin/target scope intersection at the moment the
--    session starts.
-- ============================================================================
create or replace function admin.fn_start_impersonation_session(
  p_target_user_id bigint,
  p_organization_id bigint,
  p_reason text
)
returns uuid
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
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
$$;

revoke all on function admin.fn_start_impersonation_session(bigint, bigint, text) from public;
grant execute on function admin.fn_start_impersonation_session(bigint, bigint, text) to authenticated;

create or replace function admin.fn_end_impersonation_session(
  p_session_id uuid,
  p_outcome text default 'ENDED'
)
returns void
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_initiator_id bigint;
begin
  if p_outcome not in ('ENDED', 'REVOKED', 'EXPIRED', 'ERROR') then
    raise exception 'Invalid outcome value: %', p_outcome;
  end if;

  select user_id into v_initiator_id
  from admin.app_user
  where auth_user_id = auth.uid();

  update app_audit.impersonation_audit
     set end_time = now(), outcome = p_outcome
   where session_id = p_session_id
     and initiator_user_id = v_initiator_id
     and end_time is null;

  if not found then
    raise exception 'No active impersonation session found for this session id and user.';
  end if;
end;
$$;

revoke all on function admin.fn_end_impersonation_session(uuid, text) from public;
grant execute on function admin.fn_end_impersonation_session(uuid, text) to authenticated;

commit;
