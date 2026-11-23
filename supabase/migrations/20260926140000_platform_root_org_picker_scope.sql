-- Druthion One -- scope the organization list shown to Platform Root to the root organization
-- plus its direct children (Level 1 + Level 2), not every organization in the tree.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Defect E (the header's organization switcher lists every organization for Platform Root) was
-- partially addressed by 20260926130000_platform_root_tenant_scope_boundary.sql, which made the
-- underlying RLS/RPC writes and grant resolution safe regardless of what the switcher shows.
-- That migration deliberately left admin.fn_can_access_organization() broad (Organization Hub's
-- own tree view legitimately needs Platform Root to see every organization to administer it) --
-- so it does not, and was never meant to, narrow this specific list.
--
-- The actual defect: src/features/auth/services/organization-context.service.ts's
-- getAllActiveOrganizationsForAdmin() runs a flat `select * from organization where status`,
-- entirely client-side, with no hierarchy filter. Confirmed live: this returns all 6 seeded
-- organizations (the platform root, its 3 direct children, and 2 grandchildren) for Platform
-- Root, when the required boundary is root + direct children only (4 rows: org 7, 8, 9, 10).
--
-- Fix: push the boundary into a SECURITY DEFINER function rather than filtering client-side, so
-- it is authoritative regardless of caller. Gates on fn_is_confirmed_administrator() and fails
-- closed to zero rows for anyone else -- the non-admin path (getOrganizationMemberships, reading
-- admin.user_organization) is untouched and does not call this function.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260926140000_platform_root_org_picker_scope_rollback.sql

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'admin.fn_is_confirmed_administrator() does not exist. Nothing was changed.';
  end if;
  if to_regclass('admin.organization') is null then
    raise exception 'admin.organization does not exist. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.organization where organization_code = 'DRUTHION_PLATFORM' and parent_organization_id is null) then
    raise exception 'No root organization with organization_code = DRUTHION_PLATFORM exists. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_platform_root_organization_picker()') is not null then
    raise exception 'admin.fn_platform_root_organization_picker() already exists. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- The picker. Root (DRUTHION_PLATFORM) + its direct children only. A grandchild
-- (e.g. Organization A -- US/India) does not appear here -- reached only by drilling into its
-- parent in Organization Hub, or via an explicit admin.user_role row, neither of which this
-- function is involved in.
-- ============================================================================
create function admin.fn_platform_root_organization_picker()
returns table(
  organization_id bigint,
  organization_name character varying,
  organization_code character varying,
  logo_path text,
  logo_updated_at timestamptz,
  status boolean
)
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select o.organization_id, o.organization_name, o.organization_code, o.logo_path, o.logo_updated_at, o.status
  from admin.organization o
  where admin.fn_is_confirmed_administrator()
    and o.status = true
    and (
      (o.organization_code = 'DRUTHION_PLATFORM' and o.parent_organization_id is null)
      or o.parent_organization_id = (
        select r.organization_id from admin.organization r
        where r.organization_code = 'DRUTHION_PLATFORM' and r.parent_organization_id is null
      )
    )
  order by o.organization_name;
$function$;

revoke all on function admin.fn_platform_root_organization_picker() from public;
grant execute on function admin.fn_platform_root_organization_picker() to authenticated;

-- ============================================================================
-- PART 2 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_row_count int;
begin
  if to_regprocedure('admin.fn_platform_root_organization_picker()') is null then
    raise exception 'POST-CONDITION FAILED: fn_platform_root_organization_picker() was not created.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_platform_root_organization_picker()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_platform_root_organization_picker.';
  end if;

  -- Simulate the confirmed administrator seeded live (admin@druthion.com, user_id 10) and confirm
  -- the row count matches root + direct children exactly, not the full 6-organization tree.
  perform set_config('request.jwt.claims', json_build_object('sub', '58470ab5-0c25-45ef-802e-94a71e1b34cd', 'role', 'authenticated')::text, true);
  select count(*) into v_row_count from admin.fn_platform_root_organization_picker();
  if v_row_count <> (
    select count(*) from admin.organization
    where status = true
      and (
        (organization_code = 'DRUTHION_PLATFORM' and parent_organization_id is null)
        or parent_organization_id = (select organization_id from admin.organization where organization_code = 'DRUTHION_PLATFORM' and parent_organization_id is null)
      )
  ) then
    raise exception 'POST-CONDITION FAILED: fn_platform_root_organization_picker returned % rows for a confirmed administrator, expected root + direct children only.', v_row_count;
  end if;
  if exists (select 1 from admin.fn_platform_root_organization_picker() where organization_code in ('ORG_A_US', 'ORG_A_IN')) then
    raise exception 'POST-CONDITION FAILED: a Level 3 (grandchild) organization was returned.';
  end if;

  raise notice 'fn_platform_root_organization_picker returns % rows (root + direct children) for a confirmed administrator.', v_row_count;
end $$;

commit;

notify pgrst, 'reload schema';
