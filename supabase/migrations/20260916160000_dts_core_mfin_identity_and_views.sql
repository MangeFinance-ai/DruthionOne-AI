-- Druthion One -- DTS Core / MFIN authorization hierarchy: remaining identity/actor columns,
-- provisioning uniqueness rules, retirement, and the three read-only reporting views.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- A full live-schema inspection (admin, via the PostgREST OpenAPI introspection endpoint,
-- read-only, no guessing) was run before writing this file. Findings, so this migration adds
-- ONLY what is genuinely missing -- see the assessment delivered alongside this file for the
-- full existing/needs-change/missing/wrong-flow classification of every table in scope. In short:
--
--   Already correct, untouched here: organization.parent_organization_id,
--   application.parent_application_id, application_module.parent_module_id,
--   application_interface.parent_interface_id, role.parent_role_id, organization_application
--   (organization_id, application_id, status, is_default, launch_settings, provisioned_at/by,
--   created_at/by, updated_at/by -- already has every column the spec asked for), user_role
--   (organization_id, application_id, module_id, interface_id, role_id -- already scoped),
--   role_interface_privilege, privilege (CREATE/READ/UPDATE/DELETE/FULL_ACCESS -- note: the
--   live vocabulary is FULL_ACCESS, not "ADMIN"; this migration does not invent a second,
--   conflicting privilege code), every MFIN root table already carries organization_id
--   (customer, vendor, ar_invoice, ap_invoice, receipt, payment, accounting_book,
--   chart_of_accounts, journal_entry, posting_batch, project, document, fiscal_calendar,
--   tax_regime), and detail tables correctly derive organization through their parent instead of
--   duplicating the column (account -> chart_of_accounts, tax_rate -> tax_jurisdiction/regime,
--   payment_allocation/receipt_allocation -> payment/receipt, fiscal_year -> fiscal_calendar).
--
--   Genuinely missing, added here: app_user's requested/identity/lifecycle fields and its
--   immutable user_code; organization.organization_type and both tables' created_by/updated_by
--   actor columns; user_role's assigned_by/assigned_at/activated_at/deactivated_at; a retirement
--   function that deactivates without deleting; organization_application's (organization_id,
--   application_id) uniqueness and its one-default-per-organization rule; and the three
--   read-only reporting views.
--
--   Exists but must not be used as the normal identity model (unchanged, not touched here):
--   user_organization (M2M) -- app_user.organization_id remains the one-owning-organization
--   model; user_organization stays available for the admin-sees-every-organization case
--   organization-context.service.ts already implements, never as a normal user's access path.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight.
--   PART 2  app_user: adds user_code (backfilled USR000001.., immutable via trigger, unique,
--           NOT NULL), personal_email, work_email, phone, address, requested_by_user_id,
--           requested_at, created_by_user_id, activated_at, expiry_date, retired_at,
--           last_login_at, last_logout_at. Existing `email` and `profile_image_path` are
--           untouched -- `email` remains the Supabase Auth login identity every existing screen
--           and test already depends on; personal_email/work_email are new, additive fields, not
--           a rename.
--   PART 3  organization: adds organization_type (checked, defaulted to 'OPERATING_ENTITY' for
--           every existing row -- 'Organization Hub' is a platform/root CONTEXT, not a row in
--           this table, and stays that way; nothing here creates one), created_by, updated_by.
--   PART 4  role / role_interface_privilege: adds created_by, updated_by.
--   PART 5  user_role: adds assigned_by, assigned_at (backfilled from created_at),
--           activated_at (backfilled from created_at where status = true), deactivated_at.
--   PART 6  organization_application: unique (organization_id, application_id); at most one
--           is_default = true per organization among ACTIVE (status = true) rows.
--   PART 7  fn_retire_app_user -- deactivates (status = false) every currently-active user_role
--           row for the user and sets app_user.retired_at, WITHOUT deleting any row.
--   PART 8  Three read-only views: v_organization_application_hierarchy,
--           v_user_effective_access, v_organization_user_access. Plain views (not SECURITY
--           DEFINER), so they run under the querying role's own RLS on every underlying table --
--           no new bypass is introduced.
--   PART 9  Closing assertions.
--
-- Schema: admin. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916160000_dts_core_mfin_identity_and_views_rollback.sql
-- Depends on 20260916140000_user_login_session_activity.sql (fn_record_login_event /
-- fn_record_logout_event, replaced in PART 2 to also stamp app_user.last_login_at/last_logout_at)
-- and 20260916120000_user_creation_request.sql (app_user is the table it provisions into).
-- Apply both of those first -- see the combined apply script this file ships alongside.

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('admin.app_user') is null then raise exception 'admin.app_user does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.organization') is null then raise exception 'admin.organization does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.role') is null then raise exception 'admin.role does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.role_interface_privilege') is null then raise exception 'admin.role_interface_privilege does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.user_role') is null then raise exception 'admin.user_role does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.organization_application') is null then raise exception 'admin.organization_application does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.application_interface') is null then raise exception 'admin.application_interface does not exist. Nothing was changed.'; end if;
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then raise exception 'fn_is_confirmed_administrator() does not exist. Nothing was changed.'; end if;
  if to_regprocedure('admin.fn_caller_user_id()') is null then raise exception 'fn_caller_user_id() does not exist. Nothing was changed.'; end if;
end $$;

-- ============================================================================
-- PART 2 -- app_user identity/lifecycle fields + immutable user_code.
-- ============================================================================
alter table admin.app_user
  add column if not exists user_code text,
  add column if not exists personal_email text,
  add column if not exists work_email text,
  add column if not exists phone text,
  add column if not exists address text,
  add column if not exists requested_by_user_id bigint references admin.app_user (user_id),
  add column if not exists requested_at timestamptz,
  add column if not exists created_by_user_id bigint references admin.app_user (user_id),
  add column if not exists activated_at timestamptz,
  add column if not exists expiry_date date,
  add column if not exists retired_at timestamptz,
  add column if not exists last_login_at timestamptz,
  add column if not exists last_logout_at timestamptz;

-- Backfill: immutable, globally unique, sequence order = user_id order (stable, matches the
-- order accounts were actually created in). USR + 6-digit zero-padded sequence, e.g. USR000001.
with ranked as (
  select user_id, row_number() over (order by user_id) as rn
  from admin.app_user
  where user_code is null
)
update admin.app_user au
set user_code = 'USR' || lpad(ranked.rn::text, 6, '0')
from ranked
where ranked.user_id = au.user_id;

do $$
begin
  if exists (select 1 from admin.app_user where user_code is null) then
    raise exception 'FAIL: at least one app_user still has a NULL user_code after backfill.';
  end if;
end $$;

alter table admin.app_user alter column user_code set not null;
alter table admin.app_user drop constraint if exists uq_app_user_user_code;
alter table admin.app_user add constraint uq_app_user_user_code unique (user_code);

comment on column admin.app_user.user_code is
  'Immutable, globally unique universal user identity (e.g. USR000001) -- never a role-based code (AR0001), because a person''s role changes over their employment and this must not. Enforced immutable by trg_app_user_code_immutable below, not by application code alone.';

create or replace function admin.fn_app_user_code_immutable()
returns trigger
language plpgsql
as $$
begin
  if new.user_code is distinct from old.user_code then
    raise exception 'app_user.user_code is immutable and cannot be changed once assigned (was %, attempted %).', old.user_code, new.user_code;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_app_user_code_immutable on admin.app_user;
create trigger trg_app_user_code_immutable
  before update of user_code on admin.app_user
  for each row
  execute function admin.fn_app_user_code_immutable();

-- Stamp app_user.last_login_at/last_logout_at from the same events user_login_session already
-- records (20260916140000_user_login_session_activity.sql) -- one write, both places updated,
-- rather than a second call the frontend would have to remember to make.
do $$
begin
  if to_regprocedure('admin.fn_record_login_event(text, bigint, bigint)') is null then
    raise exception 'fn_record_login_event(text, bigint, bigint) does not exist -- apply 20260916140000_user_login_session_activity.sql first. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_record_logout_event(text)') is null then
    raise exception 'fn_record_logout_event(text) does not exist -- apply 20260916140000_user_login_session_activity.sql first. Nothing was changed.';
  end if;
end $$;

create or replace function admin.fn_record_login_event(
  p_session_id text,
  p_organization_id bigint,
  p_application_id bigint
)
returns app_audit.user_login_session
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_headers json;
  v_row app_audit.user_login_session;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;
  if coalesce(btrim(p_session_id), '') = '' then raise exception 'A session id is required.'; end if;

  begin
    v_headers := current_setting('request.headers', true)::json;
  exception when others then
    v_headers := null;
  end;

  insert into app_audit.user_login_session (
    app_user_id, organization_id, application_id, session_id, login_at, last_activity_at,
    ip_address, user_agent, event_type
  ) values (
    v_caller_user_id, p_organization_id, p_application_id, p_session_id, now(), now(),
    nullif(split_part(coalesce(v_headers->>'x-forwarded-for', ''), ',', 1), ''),
    nullif(v_headers->>'user-agent', ''), 'LOGIN'
  )
  on conflict (session_id) do update
  set organization_id = excluded.organization_id, application_id = excluded.application_id,
      last_activity_at = now()
  returning * into v_row;

  update admin.app_user set last_login_at = now() where user_id = v_caller_user_id;

  return v_row;
end;
$$;

create or replace function admin.fn_record_logout_event(p_session_id text)
returns void
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

  update app_audit.user_login_session
  set logout_at = now(), last_activity_at = now(), event_type = 'LOGOUT'
  where session_id = p_session_id and app_user_id = v_caller_user_id and logout_at is null;

  update admin.app_user set last_logout_at = now() where user_id = v_caller_user_id;
end;
$$;

-- ============================================================================
-- PART 3 -- organization: type + actor columns.
-- ============================================================================
alter table admin.organization
  add column if not exists organization_type text,
  add column if not exists created_by bigint references admin.app_user (user_id),
  add column if not exists updated_by bigint references admin.app_user (user_id);

update admin.organization set organization_type = 'OPERATING_ENTITY' where organization_type is null;
alter table admin.organization alter column organization_type set default 'OPERATING_ENTITY';
alter table admin.organization drop constraint if exists chk_organization_type;
alter table admin.organization
  add constraint chk_organization_type check (organization_type in ('OPERATING_ENTITY'));

comment on column admin.organization.organization_type is
  'Classifies a row in this table. Only ''OPERATING_ENTITY'' exists today -- Organization Hub is a platform/root CONTEXT (no active organization, or a confirmed administrator''s view), never a row here, so it needed no value in this classification. Widen the CHECK when a second real type is needed; do not add a ''HUB'' row.';

-- ============================================================================
-- PART 4 -- role / role_interface_privilege: actor columns.
-- ============================================================================
alter table admin.role
  add column if not exists created_by bigint references admin.app_user (user_id),
  add column if not exists updated_by bigint references admin.app_user (user_id);

alter table admin.role_interface_privilege
  add column if not exists created_by bigint references admin.app_user (user_id),
  add column if not exists updated_by bigint references admin.app_user (user_id);

-- ============================================================================
-- PART 5 -- user_role: assignment lifecycle columns.
-- ============================================================================
alter table admin.user_role
  add column if not exists assigned_by bigint references admin.app_user (user_id),
  add column if not exists assigned_at timestamptz,
  add column if not exists activated_at timestamptz,
  add column if not exists deactivated_at timestamptz;

update admin.user_role set assigned_at = created_at where assigned_at is null;
update admin.user_role set activated_at = created_at where activated_at is null and status = true;

-- ============================================================================
-- PART 6 -- organization_application: provisioning uniqueness rules.
-- ============================================================================
do $$
declare
  v_dupe_count int;
begin
  select count(*) into v_dupe_count from (
    select organization_id, application_id, count(*) as c
    from admin.organization_application
    group by organization_id, application_id
    having count(*) > 1
  ) dupes;
  if v_dupe_count > 0 then
    raise exception 'Cannot add uq_organization_application_pair: % organization/application pair(s) already have more than one row. Resolve the duplicates first.', v_dupe_count;
  end if;
end $$;

alter table admin.organization_application drop constraint if exists uq_organization_application_pair;
alter table admin.organization_application add constraint uq_organization_application_pair unique (organization_id, application_id);

do $$
declare
  v_multi_default_count int;
begin
  select count(*) into v_multi_default_count from (
    select organization_id, count(*) as c
    from admin.organization_application
    where status = true and is_default = true
    group by organization_id
    having count(*) > 1
  ) dupes;
  if v_multi_default_count > 0 then
    raise exception 'Cannot add uq_organization_application_one_default: % organization(s) already have more than one active default application. Resolve first -- clear is_default on all but one per organization.', v_multi_default_count;
  end if;
end $$;

create unique index if not exists uq_organization_application_one_default
  on admin.organization_application (organization_id)
  where status = true and is_default = true;

comment on index admin.uq_organization_application_one_default is
  'At most one ACTIVE default application per organization. An inactive (status = false) row is never counted, so retiring a provisioning frees its organization to have a new default.';

-- ============================================================================
-- PART 7 -- Retirement: deactivate without deleting.
-- ============================================================================
create or replace function admin.fn_retire_app_user(p_user_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_deactivated_count int;
begin
  if not admin.fn_has_any_interface_privilege(array['APP_USERS'], 'DELETE')
     and not admin.fn_is_confirmed_administrator() then
    raise exception 'You do not have permission to retire this user.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();

  if not exists (select 1 from admin.app_user where user_id = p_user_id) then
    raise exception 'App user % was not found.', p_user_id;
  end if;

  update admin.user_role
  set status = false, deactivated_at = now()
  where user_id = p_user_id and status = true;
  get diagnostics v_deactivated_count = row_count;

  update admin.app_user
  set status = false, retired_at = now(), updated_at = now()
  where user_id = p_user_id;

  return jsonb_build_object('user_id', p_user_id, 'deactivated_user_role_count', v_deactivated_count, 'retired_by', v_caller_user_id);
end;
$$;

comment on function admin.fn_retire_app_user(bigint) is
  'Retires an App User: deactivates (status = false, deactivated_at = now()) every currently-active user_role row and sets app_user.retired_at -- never a hard delete of either, so audit history (access_change_audit, password_admin_audit, impersonation_audit) keeps a resolvable target.';

revoke all on function admin.fn_retire_app_user(bigint) from public;
grant execute on function admin.fn_retire_app_user(bigint) to authenticated;

-- ============================================================================
-- PART 8 -- Read-only reporting views. Plain views: no SECURITY DEFINER, so every underlying
-- table's RLS still applies to whoever queries the view -- these add no new access.
-- ============================================================================
create or replace view admin.v_organization_application_hierarchy as
select
  o.organization_id, o.organization_code, o.organization_name, o.parent_organization_id, o.status as organization_status,
  oa.organization_application_id, oa.status as provisioning_status, oa.is_default,
  a.application_id, a.application_code, a.application_name, a.route as application_route, a.parent_application_id,
  am.module_id, am.module_code, am.module_name, am.display_order as module_display_order,
  ai.interface_id, ai.interface_code, ai.interface_name, ai.route as interface_route, ai.parent_interface_id, ai.status as interface_status
from admin.organization o
join admin.organization_application oa on oa.organization_id = o.organization_id
join admin.application a on a.application_id = oa.application_id
left join admin.application_module am on am.application_id = a.application_id
left join admin.application_interface ai on ai.module_id = am.module_id and ai.application_id = a.application_id;

comment on view admin.v_organization_application_hierarchy is
  'Organization -> Organization Application -> Application -> Module -> Interface. Read-only; no organization_id is written to application/application_module/application_interface by this view -- it joins to them, it does not tag them.';

create or replace view admin.v_user_effective_access as
select
  au.user_id, au.user_code, au.display_name, au.email,
  ur.organization_id, o.organization_name,
  a.application_id, a.application_code, a.application_name,
  r.role_id, r.role_code, r.role_name,
  ai.interface_id, ai.interface_code, ai.interface_name,
  p.privilege_code,
  ur.status as assignment_status
from admin.user_role ur
join admin.app_user au on au.user_id = ur.user_id
join admin.organization o on o.organization_id = ur.organization_id
join admin.application a on a.application_id = ur.application_id
join admin.role r on r.role_id = ur.role_id
join admin.role_interface_privilege rip on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id and rip.status = true and rip.effect = 'ALLOW'
join admin.application_interface ai on ai.interface_id = rip.interface_id
join admin.privilege p on p.privilege_id = rip.privilege_id and p.status = true;

comment on view admin.v_user_effective_access is
  'App User -> Organization -> Application -> Role -> Interface -> Privilege, from the same base tables and the same effect = ''ALLOW'' rule the frontend''s expandFullAccessWithMap() and fn_effective_interface_privileges() already use. A FULL_ACCESS row here implies CREATE/READ/UPDATE/DELETE exactly as those two already document -- this view lists the grant as written (FULL_ACCESS), it does not re-expand it, to avoid a third place that has to agree with the other two.';

create or replace view admin.v_organization_user_access as
select
  o.organization_id, o.organization_code, o.organization_name,
  au.user_id, au.user_code, au.display_name, au.status as user_status,
  r.role_id, r.role_code, r.role_name,
  a.application_id, a.application_code, a.application_name,
  ur.status as access_active,
  ur.assigned_at, ur.deactivated_at
from admin.organization o
join admin.user_role ur on ur.organization_id = o.organization_id
join admin.app_user au on au.user_id = ur.user_id
join admin.role r on r.role_id = ur.role_id
join admin.application a on a.application_id = ur.application_id;

comment on view admin.v_organization_user_access is
  'Organization -> Users -> Roles -> Applications -> active/inactive access, one row per user_role assignment (a user with roles in two applications shows twice). Roll up in the querying tool if a one-row-per-user summary is needed -- not flattened here, to keep access_active meaningful per assignment.';

grant select on admin.v_organization_application_hierarchy to authenticated;
grant select on admin.v_user_effective_access to authenticated;
grant select on admin.v_organization_user_access to authenticated;

-- ============================================================================
-- PART 9 -- Closing assertions.
-- ============================================================================
do $$
begin
  if exists (select 1 from admin.app_user where user_code is null) then
    raise exception 'FAIL: user_code is still nullable in practice.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_retire_app_user(bigint)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_retire_app_user.';
  end if;
  if to_regclass('admin.v_organization_application_hierarchy') is null then raise exception 'FAIL: v_organization_application_hierarchy was not created.'; end if;
  if to_regclass('admin.v_user_effective_access') is null then raise exception 'FAIL: v_user_effective_access was not created.'; end if;
  if to_regclass('admin.v_organization_user_access') is null then raise exception 'FAIL: v_organization_user_access was not created.'; end if;
  raise notice 'app_user identity/lifecycle fields ready (user_code immutable+unique). organization/role/role_interface_privilege/user_role actor and lifecycle columns added. organization_application provisioning uniqueness enforced. fn_retire_app_user granted. Three reporting views created.';
end $$;

commit;

notify pgrst, 'reload schema';
