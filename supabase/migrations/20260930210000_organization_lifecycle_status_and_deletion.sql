-- ============================================================================
-- Organization lifecycle: effective status, activate/deactivate, ROOT-only
-- cascade deletion.
--
-- Three parts, each dependent on the one before:
--
-- PART A -- admin.fn_is_organization_effectively_active(org_id): the one central
--   recursive ancestor-status function. An organization is effectively active only
--   when its own stored status is true AND every ancestor's stored status is true.
--   Deactivating a parent never rewrites a child's stored status -- reactivating the
--   parent alone is enough to restore an otherwise-active child.
--
--   Wired into the two functions that decide almost everything else:
--     * admin.fn_effective_interface_privileges -- now returns NOTHING for an
--       organization that is not effectively active, for anyone (ROOT's own home
--       organization is always effectively active, so this never restricts ROOT
--       there). Every RLS policy on every WFO/MFIN tenant table, and the RBAC
--       "can manage" oracles, reach this function through
--       admin.fn_has_interface_privilege_in_org -- one change, and inactive-org data
--       access is blocked everywhere that already depended on it.
--     * admin.fn_is_confirmed_administrator_in_org -- ROOT's "I may operate inside
--       this organization" gate (switching, implicit grants) now requires effective
--       status too. admin.fn_can_access_organization keeps ROOT able to READ any
--       organization that exists (Organization Hub must still show, and Edit
--       Organization must still be able to reactivate, a deactivated branch), but an
--       ORDINARY member's access now requires the organization to be effectively
--       active, not merely its own row.
--   admin.fn_switch_organization additionally refuses to switch into an organization
--   that is not effectively active -- "not available in Switch Organization".
--
-- PART B -- status change. admin.fn_protect_organization_hierarchy (the existing
--   trigger that already refuses to deactivate or reparent the platform provider)
--   gains the authorization rule for an ordinary status-only change: ROOT may change
--   any non-provider organization; anyone else needs ORGANIZATIONS/UPDATE AND the
--   target must be their own active organization or a direct child of it. This is
--   the single enforcement point regardless of how the UPDATE reaches the table --
--   RLS, the new RPC below, or anything else -- since RLS itself is bypassed by every
--   SECURITY DEFINER routine that touches this table.
--   admin.fn_set_organization_status(org_id, status, reason) is a thin, audited
--   wrapper: compute the impact (descendants/users/applications), perform the
--   UPDATE (the trigger authorizes it), write admin.organization_status_audit,
--   return the summary the confirmation dialog already showed as a preview.
--   admin.fn_organization_status_impact(org_id) is the shared counting query, used
--   both for that preview and inside the RPC itself.
--
-- PART C -- ROOT-only cascade deletion. admin.organization.deletion_pending guards
--   against a double submission. admin.fn_preview_organization_deletion(org_id)
--   counts what would be removed, for the confirmation dialog.
--   admin.fn_delete_organization_cascade(org_id, confirmation, reason) is the one
--   protected transactional operation: validates confirmed ROOT status, that the
--   caller's ACTIVE organization is the provider itself, that the target is not the
--   provider, exists, is not already deletion-pending, that confirmation = 'DELETE'
--   and a reason was given -- then deletes tenant-owned rows across admin/mfin/wfo in
--   dependency order (inspected live against this database's actual FK graph, not
--   assumed), preserves audit evidence by detaching (nulling the organization/user
--   reference) rather than deleting audit rows, records a permanent manifest in
--   admin.organization_deletion_manifest, and returns the auth_user_ids the calling
--   Edge Function must delete from Supabase Auth afterward (an external system this
--   transaction cannot reach or roll back).
-- ============================================================================


-- ============================================================================
-- PART A.0 -- the central effective-status function
-- ============================================================================
create or replace function admin.fn_is_organization_effectively_active(p_organization_id bigint)
returns boolean
language sql stable security definer
set search_path = admin, pg_temp
as $$
  with recursive ancestry as (
    select organization_id, parent_organization_id, status
    from admin.organization
    where organization_id = p_organization_id
    union all
    select o.organization_id, o.parent_organization_id, o.status
    from admin.organization o
    join ancestry a on o.organization_id = a.parent_organization_id
  )
  select coalesce(bool_and(status), false) from ancestry;
$$;

alter function admin.fn_is_organization_effectively_active(bigint) owner to postgres;
revoke all on function admin.fn_is_organization_effectively_active(bigint) from public;
grant execute on function admin.fn_is_organization_effectively_active(bigint) to authenticated;


-- ============================================================================
-- PART A.1 -- fn_effective_interface_privileges: nothing for an organization that
-- is not effectively active. Every arm (explicit grant, FULL_ACCESS expansion,
-- Platform Root implicit expansion) is otherwise byte-for-byte the live body from
-- 20260930200000 -- only the final SELECT's WHERE clause is new.
-- ============================================================================
CREATE OR REPLACE FUNCTION "admin"."fn_effective_interface_privileges"("p_user_id" bigint, "p_organization_id" bigint) RETURNS TABLE("interface_id" bigint, "privilege_id" bigint)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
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
  ),
  effective as (
    select g.interface_id, g.privilege_id
    from granted g
    join admin.privilege p on p.privilege_id = g.privilege_id
    where p.privilege_code <> 'FULL_ACCESS'
    union
    select g.interface_id, cp.privilege_id
    from granted g
    join admin.privilege p on p.privilege_id = g.privilege_id
    join admin.privilege cp on cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
    where p.privilege_code = 'FULL_ACCESS'
    union
    select ai.interface_id, cp.privilege_id
    from admin.application_interface ai
    join admin.application a
      on a.application_id = ai.application_id
     and a.status = true
    cross join admin.privilege cp
    where cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
      and ai.status = true
      and admin.fn_user_holds_admin_role(p_user_id)
      and exists (
        select 1 from admin.organization o
        where o.organization_id = p_organization_id
          and o.status = true
      )
  )
  -- ⚠️ 20260930210000: THE ONE NEW LINE. An organization that is not effectively
  --    active (its own status, or any ancestor's) grants nothing to anyone here --
  --    including a Platform Root whose home organization this is not. ROOT's own
  --    home organization (admin.fn_provider_organization_id()) is protected from
  --    ever being deactivated by fn_protect_organization_hierarchy, so this can
  --    never lock ROOT out of Administration.
  select distinct e.interface_id, e.privilege_id
  from effective e
  where admin.fn_is_organization_effectively_active(p_organization_id);
$$;


-- ============================================================================
-- PART A.2 -- fn_is_confirmed_administrator_in_org: ROOT's "may operate inside
-- this organization" gate now requires effective status, not merely the org's own
-- raw row. Used by switch/application eligibility and the implicit-grant-tree read
-- -- never by fn_can_access_organization, which stays below.
-- ============================================================================
CREATE OR REPLACE FUNCTION "admin"."fn_is_confirmed_administrator_in_org"("p_organization_id" bigint) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select
    admin.fn_is_confirmed_administrator()
    and admin.fn_is_organization_effectively_active(p_organization_id);
$$;


-- ============================================================================
-- PART A.3 -- fn_can_access_organization: split what used to be one AND'd
-- condition into three questions. ROOT may always read/manage an existing
-- organization regardless of status -- Organization Hub and Edit Organization must
-- be able to see and reactivate a deactivated branch, which is impossible if the
-- single row read to show that toggle is itself blocked. An ordinary member's own
-- access requires the organization to be EFFECTIVELY active (own status and every
-- ancestor's), which is the actual new restriction: a member of a deactivated
-- organization, or of an active descendant beneath a deactivated ancestor, loses
-- this the moment either goes inactive.
--
-- ⚠️ THE THIRD DISJUNCT IS NEW, AND NARROW ON PURPOSE. An Organization
--    Administrator is never an explicit admin.user_organization member of a
--    direct child it oversees -- membership is home-organization only -- so
--    without this, "activate or deactivate a direct child it is authorized to
--    manage" has no way to even READ that child's row into Edit Organization in
--    the first place. Bounded to exactly one level (child.parent_organization_id
--    = an organization the caller is an active member of), requires a real
--    ORGANIZATIONS/READ grant there, and does NOT require the CHILD's own
--    effective status -- viewing (and therefore reactivating) a deactivated
--    direct child must not depend on it already being active. It grants
--    visibility only; fn_effective_interface_privileges still returns nothing
--    for that child's own tenant data if it is not effectively active.
-- ============================================================================
CREATE OR REPLACE FUNCTION "admin"."fn_can_access_organization"("p_organization_id" bigint) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$

    SELECT
        p_organization_id IS NOT NULL

        AND EXISTS (
            SELECT 1
            FROM admin.organization o
            WHERE o.organization_id = p_organization_id
        )

        AND (

            -- Platform Root / global ADMIN: any EXISTING organization, active or
            -- not -- management and reactivation must not require the thing being
            -- reactivated to already be active.
            admin.fn_is_confirmed_administrator()

            OR

            -- Explicit membership: requires EFFECTIVE status now, not merely the
            -- organization's own row.
            (
                admin.fn_is_organization_effectively_active(p_organization_id)

                AND EXISTS (
                    SELECT 1

                    FROM admin.user_organization uo

                    WHERE uo.user_id =
                        admin.fn_caller_user_id()

                      AND uo.organization_id =
                        p_organization_id

                      AND uo.status = true
                )
            )

            OR

            -- Direct-child oversight (see header note above).
            EXISTS (
                SELECT 1
                FROM admin.organization child
                JOIN admin.user_organization uo
                  ON uo.organization_id = child.parent_organization_id
                 AND uo.user_id = admin.fn_caller_user_id()
                 AND uo.status = true
                WHERE child.organization_id = p_organization_id
                  AND admin.fn_has_interface_privilege_in_org(
                        child.parent_organization_id, ARRAY['ORGANIZATIONS'], 'READ')
            )

        );

$$;


-- ============================================================================
-- PART A.4 -- fn_switch_organization: an organization not effectively active is
-- not switchable into, by anyone, including ROOT (reactivating it does not require
-- operating inside it). Every other rule is unchanged from the live body.
-- ============================================================================
CREATE OR REPLACE FUNCTION "admin"."fn_switch_organization"("p_organization_id" bigint) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
declare
  v_user_id bigint;
  v_is_member boolean;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;
  if not exists (select 1 from admin.organization where organization_id = p_organization_id) then
    raise exception 'Organization % is unknown.', p_organization_id;
  end if;
  if not admin.fn_is_organization_effectively_active(p_organization_id) then
    raise exception 'Your organization is inactive. Contact your organization administrator or platform support.';
  end if;

  if admin.fn_is_confirmed_administrator() then
    null; -- effective-status check above already covers Root's eligibility here.
  else
    select exists (
      select 1 from admin.user_organization
      where user_id = v_user_id and organization_id = p_organization_id and status = true
    ) into v_is_member;

    if not v_is_member then
      raise exception 'You are not a member of this organization.';
    end if;
  end if;

  insert into admin.user_context (user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, p_organization_id, null, now())
  on conflict (user_id) do update
  set active_organization_id = excluded.active_organization_id,
      active_application_id = null,
      updated_at = now();
end;
$$;


-- ============================================================================
-- PART A.5 -- fn_switch_application: re-validates the ACTIVE organization's
-- effective status directly, in addition to every existing rule (application
-- entitlement, Root/ordinary eligibility, unchanged). This is the "next protected
-- request" re-check for a session that switched into an organization before it
-- became inactive and never explicitly re-switched -- fn_switch_organization alone
-- only guards the moment of switching.
-- ============================================================================
CREATE OR REPLACE FUNCTION "admin"."fn_switch_application"("p_application_id" bigint) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
declare
  v_user_id bigint;
  v_active_org_id bigint;
  v_authorized boolean;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if p_application_id is null then
    raise exception 'An application is required.';
  end if;

  select active_organization_id into v_active_org_id from admin.user_context where user_id = v_user_id;
  if v_active_org_id is null then
    raise exception 'No active organization. Switch organization before selecting an application.';
  end if;

  -- ⚠️ 20260930210000: THE NEW CHECK. Everything below is unchanged; this refusal
  --    fires even for a session that switched into the organization while it was
  --    still effectively active.
  if not admin.fn_is_organization_effectively_active(v_active_org_id) then
    raise exception 'Your organization is inactive. Contact your organization administrator or platform support.';
  end if;

  if not admin.fn_effective_organization_application(
    v_active_org_id,
    p_application_id
  ) then
    raise exception 'Application % is not available to the active organization.', p_application_id;
  end if;

  select exists (
    select 1
    from admin.user_role ur
    join admin.organization_role orole
      on orole.organization_id = v_active_org_id and orole.role_id = ur.role_id and orole.status = true
    join admin.role_application ra
      on ra.role_id = ur.role_id and ra.application_id = p_application_id and ra.status = true
    where ur.user_id = v_user_id and ur.organization_id = v_active_org_id and ur.status = true
  ) into v_authorized;

  if admin.fn_is_confirmed_administrator() then
    -- Root: once confirmed administrator in the active organization (now any
    -- active org, not just the provider), any application already verified
    -- as provisioned to that organization above is a valid switch target.
    v_authorized :=
      v_authorized
      or admin.fn_is_confirmed_administrator_in_org(v_active_org_id);

    if not v_authorized then
      raise exception 'Platform administrators use an application explicitly granted to them, or provisioned to the active organization.';
    end if;
  else
    if not v_authorized then
      raise exception 'You are not authorized to use this application in the active organization.';
    end if;
  end if;

  insert into admin.user_context (user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, v_active_org_id, p_application_id, now())
  on conflict (user_id) do update
  set active_application_id = excluded.active_application_id,
      updated_at = now();
end;
$$;


-- ============================================================================
-- PART B.0 -- admin.organization_status_audit: append-only status-change history.
-- ============================================================================
CREATE TABLE IF NOT EXISTS admin.organization_status_audit (
    organization_status_audit_id bigint generated always as identity primary key,
    organization_id bigint not null references admin.organization(organization_id),
    organization_code character varying not null,
    organization_name character varying not null,
    actor_user_id bigint references admin.app_user(user_id) on delete set null,
    previous_status boolean not null,
    new_status boolean not null,
    reason text,
    descendant_count integer not null default 0,
    affected_user_count integer not null default 0,
    created_at timestamp with time zone not null default now()
);

ALTER TABLE admin.organization_status_audit ENABLE ROW LEVEL SECURITY;

-- Append-only, read by whoever can already read the organization; no client insert
-- policy -- only fn_set_organization_status (SECURITY DEFINER, owner postgres)
-- writes it, same pattern as admin.access_change_audit.
DROP POLICY IF EXISTS organization_status_audit_select ON admin.organization_status_audit;
CREATE POLICY organization_status_audit_select ON admin.organization_status_audit
  FOR SELECT USING (admin.fn_can_access_organization(organization_id));

REVOKE ALL ON TABLE admin.organization_status_audit FROM PUBLIC;
GRANT SELECT ON TABLE admin.organization_status_audit TO authenticated;
GRANT ALL ON TABLE admin.organization_status_audit TO service_role;


-- ============================================================================
-- PART B.1 -- fn_organization_status_impact: the shared counting query, used both
-- by the frontend's before-you-confirm preview and internally by
-- fn_set_organization_status for the row it writes to the audit table.
-- ============================================================================
CREATE OR REPLACE FUNCTION admin.fn_organization_status_impact(p_organization_id bigint)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = admin, pg_temp
AS $$
declare
  v_org admin.organization%rowtype;
  v_descendant_count integer;
  v_user_count integer;
  v_app_count integer;
  v_ancestor_inactive boolean;
begin
  select * into v_org from admin.organization where organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;

  if not admin.fn_can_access_organization(p_organization_id) then
    raise exception 'You do not have permission to view this organization.';
  end if;

  with recursive subtree as (
    select organization_id from admin.organization where organization_id = p_organization_id
    union all
    select o.organization_id
    from subtree s
    join admin.organization o on o.parent_organization_id = s.organization_id
  )
  select count(*) - 1 into v_descendant_count from subtree;

  with recursive subtree as (
    select organization_id from admin.organization where organization_id = p_organization_id
    union all
    select o.organization_id
    from subtree s
    join admin.organization o on o.parent_organization_id = s.organization_id
  )
  select count(distinct au.user_id) into v_user_count
  from admin.app_user au
  where au.organization_id in (select organization_id from subtree)
    and au.status = true;

  select count(*) into v_app_count
  from admin.organization_application oa
  where oa.organization_id = p_organization_id and oa.status = true;

  v_ancestor_inactive :=
    v_org.parent_organization_id is not null
    and not admin.fn_is_organization_effectively_active(v_org.parent_organization_id);

  return jsonb_build_object(
    'organization_id', v_org.organization_id,
    'organization_code', v_org.organization_code,
    'organization_name', v_org.organization_name,
    'current_status', v_org.status,
    'effectively_active', admin.fn_is_organization_effectively_active(p_organization_id),
    'ancestor_inactive', v_ancestor_inactive,
    'descendant_count', v_descendant_count,
    'affected_user_count', v_user_count,
    'active_application_count', v_app_count
  );
end;
$$;

alter function admin.fn_organization_status_impact(bigint) owner to postgres;
revoke all on function admin.fn_organization_status_impact(bigint) from public;
grant execute on function admin.fn_organization_status_impact(bigint) to authenticated;


-- ============================================================================
-- PART B.2 -- fn_protect_organization_hierarchy: adds the AUTHORIZATION rule for
-- a status-only change (the parent-move rule below it is untouched, verbatim).
-- Previously this trigger did nothing for a status-only update beyond the
-- provider-protection check at the top -- RLS's organization_update policy
-- decided everything else, which does not apply to a SECURITY DEFINER function
-- writing this table directly (it bypasses RLS as the table owner). Making this
-- trigger itself the authority means every write path -- RLS, this migration's
-- own fn_set_organization_status, anything else -- is authorized identically.
-- ============================================================================
CREATE OR REPLACE FUNCTION "admin"."fn_protect_organization_hierarchy"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
declare
  v_provider        bigint;
  v_parent_changed  boolean;
  v_status_changed  boolean;
  v_old_tenant      bigint;
  v_new_tenant      bigint;
  v_caller_id       bigint;
  v_caller_active_org bigint;
begin
  v_provider       := admin.fn_provider_organization_id();
  v_parent_changed := new.parent_organization_id is distinct from old.parent_organization_id;
  v_status_changed := new.status is distinct from old.status;

  -- ══ 1. PROVIDER PROTECTION ═══════════════════════════════════════════════
  if v_provider is not null and new.organization_id = v_provider then
    if new.parent_organization_id is not null then
      raise exception 'The platform provider organization must remain a root. Reparenting it would revoke every administrator''s authority platform-wide (organization_id %).', v_provider;
    end if;
    if new.status is distinct from true then
      raise exception 'The platform provider organization must remain active. Deactivating it would revoke every administrator''s authority platform-wide (organization_id %).', v_provider;
    end if;
  end if;

  -- ══ 1B. STATUS-CHANGE AUTHORIZATION ═══════════════════════════════════════
  -- ⚠️ 20260930210000: NEW. Runs for every status-only change on a non-provider
  --    row (the provider's own status change already raised above, unconditionally,
  --    for every caller). ROOT may change any non-provider organization's status.
  --    Anyone else needs ORGANIZATIONS/UPDATE on the row AND the target must be
  --    their own active organization or a direct child of it -- matching "may
  --    activate/deactivate its own organization, or a direct child it is
  --    authorized to manage", not any organization it merely has a grant on.
  if v_status_changed and not (v_provider is not null and new.organization_id = v_provider) then
    if not admin.fn_is_confirmed_administrator() then
      v_caller_id := admin.fn_caller_user_id();
      if v_caller_id is null then
        raise exception 'No active app user found for the current session.';
      end if;

      select active_organization_id into v_caller_active_org
      from admin.user_context where user_id = v_caller_id;

      if not (
        admin.fn_has_interface_privilege_in_org(new.organization_id, array['ORGANIZATIONS'], 'UPDATE')
        and v_caller_active_org is not null
        and (
          new.organization_id = v_caller_active_org
          or new.parent_organization_id = v_caller_active_org
        )
      ) then
        raise exception 'You do not have permission to change the status of organization %.', new.organization_id;
      end if;
    end if;
  end if;

  -- Nothing below concerns a row whose parent did not move.
  if not v_parent_changed then
    return new;
  end if;

  -- ══ 2. AUTHORITY -- UNCHANGED ═════════════════════════════════════════════
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed Platform Administrator may change an organization''s parent.';
  end if;

  -- ══ 3. CONCURRENCY ═══════════════════════════════════════════════════════
  perform pg_advisory_xact_lock(4924017023110001::bigint);

  -- ══ 4. SELF-PARENT ═══════════════════════════════════════════════════════
  if new.parent_organization_id = new.organization_id then
    raise exception 'An organization cannot be its own parent (organization_id %).', new.organization_id;
  end if;

  -- ══ 5. TARGET PARENT MUST NOT BE INSIDE THE MOVING SUBTREE ═══════════════
  if exists (
    with recursive subtree as (
      select o.organization_id,
             1                        as depth,
             array[o.organization_id] as visited
      from admin.organization o
      where o.organization_id = new.organization_id
      union all
      select child.organization_id,
             s.depth + 1,
             array_append(s.visited, child.organization_id)
      from subtree s
      join admin.organization child
        on child.parent_organization_id = s.organization_id
      where s.depth < 64
        and not (child.organization_id = any (s.visited))
    )
    select 1 from subtree where organization_id = new.parent_organization_id
  ) then
    raise exception 'This move would create a circular organization hierarchy: organization % is inside the subtree of organization %.', new.parent_organization_id, new.organization_id;
  end if;

  -- ══ 6. ORPHAN ATTACHMENT ═══════════════════════════════════════════════
  if old.parent_organization_id is null
     and v_provider is not null
     and new.parent_organization_id = v_provider
     and old.organization_id is distinct from v_provider then
    return new;
  end if;

  -- ══ 7. PROVIDER IS THE ONLY ROOT ═════════════════════════════════════════
  if new.parent_organization_id is null then
    raise exception 'Only the platform provider organization may be a root. Organization % cannot be promoted to a root.', new.organization_id;
  end if;

  -- ══ 8. TENANT BOUNDARY ═══════════════════════════════════════════════════
  if old.parent_organization_id is not distinct from v_provider then
    raise exception 'A tenant root organization must remain a direct child of the platform provider (organization_id %).', new.organization_id;
  end if;

  v_old_tenant := admin.fn_tenant_root_organization_id(new.organization_id);
  v_new_tenant := admin.fn_tenant_root_organization_id(new.parent_organization_id);

  if v_old_tenant is null then
    raise exception 'Organization % is not connected to the canonical provider hierarchy, so its tenant cannot be established. Refusing the move rather than inventing one.', new.organization_id;
  end if;
  if v_new_tenant is null then
    raise exception 'The proposed parent (organization %) is not inside a tenant of the canonical provider hierarchy. Organization % cannot be moved there.', new.parent_organization_id, new.organization_id;
  end if;
  if v_old_tenant <> v_new_tenant then
    raise exception 'Cross-tenant moves are not permitted through a generic update. Organization % belongs to tenant %, and the proposed parent belongs to tenant %.', new.organization_id, v_old_tenant, v_new_tenant;
  end if;

  return new;
end;
$$;


-- ============================================================================
-- PART B.3 -- fn_set_organization_status: the one RPC "Save"/"Activate"/
-- "Deactivate" call the Edit Organization page uses. Computes the impact,
-- performs the update (the trigger above authorizes and protects the provider),
-- writes the audit row, returns the same shape the preview function returns plus
-- the audit reference.
-- ============================================================================
CREATE OR REPLACE FUNCTION admin.fn_set_organization_status(
  p_organization_id bigint,
  p_status boolean,
  p_reason text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = admin, pg_temp
AS $$
declare
  v_caller_id bigint;
  v_before jsonb;
  v_org admin.organization%rowtype;
  v_audit_id bigint;
begin
  v_caller_id := admin.fn_caller_user_id();
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if p_organization_id is null or p_status is null then
    raise exception 'An organization and a status are required.';
  end if;

  -- Impact/preview, computed BEFORE the write (previous_status is what it says).
  v_before := admin.fn_organization_status_impact(p_organization_id);

  select * into v_org from admin.organization where organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;

  if (v_before ->> 'current_status')::boolean is not distinct from p_status then
    -- No-op: still audited, so a "Save Changes" that doesn't touch status never
    -- fires the trigger's authorization path unnecessarily, but an explicit
    -- Activate/Deactivate on a status that already matches is a no-op worth a
    -- clear answer rather than a silent success.
    return v_before || jsonb_build_object('changed', false, 'previous_status', v_org.status, 'new_status', p_status);
  end if;

  update admin.organization set status = p_status where organization_id = p_organization_id;

  insert into admin.organization_status_audit
    (organization_id, organization_code, organization_name, actor_user_id,
     previous_status, new_status, reason, descendant_count, affected_user_count)
  values
    (p_organization_id, v_org.organization_code, v_org.organization_name, v_caller_id,
     v_org.status, p_status, p_reason,
     coalesce((v_before ->> 'descendant_count')::int, 0),
     coalesce((v_before ->> 'affected_user_count')::int, 0))
  returning organization_status_audit_id into v_audit_id;

  return admin.fn_organization_status_impact(p_organization_id)
    || jsonb_build_object('changed', true, 'previous_status', v_org.status, 'new_status', p_status, 'audit_reference', v_audit_id);
end;
$$;

alter function admin.fn_set_organization_status(bigint, boolean, text) owner to postgres;
revoke all on function admin.fn_set_organization_status(bigint, boolean, text) from public;
grant execute on function admin.fn_set_organization_status(bigint, boolean, text) to authenticated;


-- ============================================================================
-- PART C.0 -- deletion_pending guard column, and the permanent deletion manifest.
-- The manifest has NO live foreign key to admin.organization -- it is the durable
-- record that survives the organization it describes. organization_id is kept as
-- a plain bigint (not a reference) for exactly that reason.
-- ============================================================================
ALTER TABLE admin.organization
  ADD COLUMN IF NOT EXISTS deletion_pending boolean NOT NULL DEFAULT false;

CREATE TABLE IF NOT EXISTS admin.organization_deletion_manifest (
    organization_deletion_manifest_id bigint generated always as identity primary key,
    organization_id bigint not null,
    organization_code character varying not null,
    organization_name character varying not null,
    parent_organization_id bigint,
    actor_user_id bigint references admin.app_user(user_id) on delete set null,
    reason text not null,
    deleted_at timestamp with time zone not null default now(),
    descendant_organization_ids bigint[] not null default '{}',
    deletion_counts jsonb not null default '{}'::jsonb,
    auth_cleanup_status jsonb not null default '[]'::jsonb
);

ALTER TABLE admin.organization_deletion_manifest ENABLE ROW LEVEL SECURITY;

-- ROOT-only read (the organization it describes no longer exists, so
-- fn_can_access_organization has nothing left to check against).
DROP POLICY IF EXISTS organization_deletion_manifest_select ON admin.organization_deletion_manifest;
CREATE POLICY organization_deletion_manifest_select ON admin.organization_deletion_manifest
  FOR SELECT USING (admin.fn_is_confirmed_administrator());

REVOKE ALL ON TABLE admin.organization_deletion_manifest FROM PUBLIC;
GRANT SELECT ON TABLE admin.organization_deletion_manifest TO authenticated;
GRANT ALL ON TABLE admin.organization_deletion_manifest TO service_role;


-- ============================================================================
-- PART C.1 -- fn_preview_organization_deletion: read-only counts for the
-- high-risk confirmation dialog. Same subtree walk fn_organization_status_impact
-- uses, extended with the record types the delete itself will remove.
-- ============================================================================
CREATE OR REPLACE FUNCTION admin.fn_preview_organization_deletion(p_organization_id bigint)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = admin, pg_temp
AS $$
declare
  v_org admin.organization%rowtype;
  v_provider bigint;
  v_org_ids bigint[];
  v_role_ids bigint[];
  v_descendant_count integer;
  v_app_user_count integer;
  v_employee_count integer;
  v_role_count integer;
  v_app_assignment_count integer;
  v_location_count integer;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may preview or perform a permanent organization deletion.';
  end if;

  select * into v_org from admin.organization where organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;

  v_provider := admin.fn_provider_organization_id();
  if p_organization_id = v_provider then
    raise exception 'Druthion Platform Operations cannot be deleted.';
  end if;

  with recursive subtree as (
    select organization_id from admin.organization where organization_id = p_organization_id
    union all
    select o.organization_id from subtree s join admin.organization o on o.parent_organization_id = s.organization_id
  )
  select array_agg(organization_id) into v_org_ids from subtree;

  select array_agg(role_id) into v_role_ids from admin.role where organization_id = any(v_org_ids);

  select count(*) - 1 into v_descendant_count from unnest(v_org_ids) x;
  select count(*) into v_app_user_count from admin.app_user where organization_id = any(v_org_ids);
  select count(*) into v_employee_count from wfo.wfo_employee where organization_id = any(v_org_ids);
  select coalesce(array_length(v_role_ids, 1), 0) into v_role_count;
  select count(*) into v_app_assignment_count from admin.organization_application where organization_id = any(v_org_ids);
  select count(*) into v_location_count from admin.organization_location where organization_id = any(v_org_ids);

  return jsonb_build_object(
    'organization_id', v_org.organization_id,
    'organization_code', v_org.organization_code,
    'organization_name', v_org.organization_name,
    'descendant_count', v_descendant_count,
    'app_user_count', v_app_user_count,
    'employee_count', v_employee_count,
    'organization_owned_role_count', v_role_count,
    'application_assignment_count', v_app_assignment_count,
    'location_count', v_location_count,
    'already_deletion_pending', v_org.deletion_pending
  );
end;
$$;

alter function admin.fn_preview_organization_deletion(bigint) owner to postgres;
revoke all on function admin.fn_preview_organization_deletion(bigint) from public;
grant execute on function admin.fn_preview_organization_deletion(bigint) to authenticated;


-- ============================================================================
-- PART C.2 -- fn_delete_organization_cascade: the one protected transactional
-- deletion operation. Order below is leaves-before-roots throughout, inspected
-- live against this database's actual FK graph (information_schema.columns and
-- pg_constraint, not assumed) rather than relying on ON DELETE CASCADE anywhere.
--
-- Global/shared records this NEVER touches: admin.application/application_module/
-- application_interface/privilege, admin.country/state/city, mfin.currency,
-- mfin.tax_regime rows NOT organization-scoped to this subtree, and every other
-- organization's rows -- every DELETE below is bounded by v_org_ids, v_role_ids,
-- or an id set derived from one of those two.
--
-- Audit evidence: admin.access_change_audit and the app_audit.* tables carry
-- organization_id / actor_user_id as NOT NULL columns with no ON DELETE action --
-- there is no way to detach them from a row that is about to stop existing, so
-- (per this migration's own header, and the addendum's explicit fallback for
-- exactly this case) their identifying counts are folded into this function's
-- OWN permanent manifest row BEFORE those source rows are removed, rather than
-- silently losing the fact that they ever existed.
-- ============================================================================
CREATE OR REPLACE FUNCTION admin.fn_delete_organization_cascade(
  p_organization_id bigint,
  p_confirmation text,
  p_reason text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = admin, pg_temp
AS $$
declare
  v_caller_id bigint;
  v_caller_active_org bigint;
  v_provider bigint;
  v_org admin.organization%rowtype;
  v_org_ids bigint[];
  v_role_ids bigint[];
  v_app_user_ids bigint[];
  v_auth_user_ids uuid[];
  v_counts jsonb := '{}'::jsonb;
  v_rc integer;
  v_manifest_id bigint;
begin
  -- ══ 1. CALLER MUST BE A CONFIRMED ROOT SYSTEM ADMINISTRATOR ═══════════════
  v_caller_id := admin.fn_caller_user_id();
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may permanently delete an organization.';
  end if;

  -- ══ 2. CALLER MUST BE OPERATING IN THE ROOT CONTEXT ═══════════════════════
  -- A Root switched into a tenant is read-only there (see 20260930200000) and
  -- must return to Druthion Platform Operations to perform a deletion.
  v_provider := admin.fn_provider_organization_id();
  select active_organization_id into v_caller_active_org
  from admin.user_context where user_id = v_caller_id;

  if v_provider is null or v_caller_active_org is distinct from v_provider then
    raise exception 'Return to Druthion Platform Operations before performing a permanent deletion.';
  end if;

  -- ══ 3. INPUT VALIDATION ════════════════════════════════════════════════
  if p_confirmation is distinct from 'DELETE' then
    raise exception 'Type DELETE exactly to confirm this permanent deletion.';
  end if;
  if p_reason is null or btrim(p_reason) = '' then
    raise exception 'A deletion reason is required.';
  end if;

  select * into v_org from admin.organization where organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;
  if p_organization_id = v_provider then
    raise exception 'Druthion Platform Operations cannot be deleted.';
  end if;
  if v_org.deletion_pending then
    raise exception 'Organization % is already being deleted.', p_organization_id;
  end if;

  -- ══ 4. THE SUBTREE, RESOLVED ONCE ═══════════════════════════════════════
  with recursive subtree as (
    select organization_id from admin.organization where organization_id = p_organization_id
    union all
    select o.organization_id from subtree s join admin.organization o on o.parent_organization_id = s.organization_id
  )
  select array_agg(organization_id) into v_org_ids from subtree;

  -- ══ 5. MARK DELETION-PENDING ═══════════════════════════════════════════
  -- Guards a concurrent second attempt; rolls back with everything else if any
  -- later step raises.
  update admin.organization set deletion_pending = true where organization_id = any(v_org_ids);

  select array_agg(role_id) into v_role_ids from admin.role where organization_id = any(v_org_ids);
  select array_agg(user_id) into v_app_user_ids from admin.app_user where organization_id = any(v_org_ids);
  select array_agg(auth_user_id) into v_auth_user_ids
  from admin.app_user where organization_id = any(v_org_ids) and auth_user_id is not null;

  -- ══ 6. AUDIT EVIDENCE -- FOLD IDENTIFYING COUNTS INTO THE MANIFEST, THEN
  --       REMOVE THE ROWS THAT CANNOT BE DETACHED (see header note) ═════════
  v_counts := v_counts || jsonb_build_object(
    'app_audit_event', (select count(*) from app_audit.event where organization_id = any(v_org_ids)),
    'app_audit_access_change_audit', (select count(*) from app_audit.access_change_audit where organization_id = any(v_org_ids)),
    'app_audit_impersonation_audit', (select count(*) from app_audit.impersonation_audit where organization_id = any(v_org_ids)),
    'app_audit_user_login_session', (select count(*) from app_audit.user_login_session where organization_id = any(v_org_ids) or app_user_id = any(v_app_user_ids)),
    'admin_access_change_audit', (select count(*) from admin.access_change_audit where organization_id = any(v_org_ids))
  );

  delete from app_audit.event where organization_id = any(v_org_ids);
  delete from app_audit.access_change_audit where organization_id = any(v_org_ids);
  delete from app_audit.impersonation_audit where organization_id = any(v_org_ids);
  delete from app_audit.user_login_session where organization_id = any(v_org_ids) or app_user_id = any(v_app_user_ids);
  delete from admin.access_change_audit where organization_id = any(v_org_ids);
  delete from admin.organization_status_audit where organization_id = any(v_org_ids);

  -- password_admin_audit is not organization-scoped and survives; only detach the
  -- user references it is allowed to (both nullable).
  update app_audit.password_admin_audit set target_user_id = null where target_user_id = any(v_app_user_ids);
  update app_audit.password_admin_audit set actor_user_id = null where actor_user_id = any(v_app_user_ids);
  update app_audit.installation_state set completed_by_user_id = null where completed_by_user_id = any(v_app_user_ids);

  -- ══ 7. WFO -- LEAVES BEFORE wfo_employee/wfo_department, WHICH ARE
  --       CIRCULAR (department.manager_employee_id <-> employee.department_id) ══
  delete from wfo.wfo_employee_address        where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_certification  where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_compensation   where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_contact        where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_document       where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_manager_history where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_personal       where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_project        where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_skill          where organization_id = any(v_org_ids);
  delete from wfo.wfo_leave_request           where organization_id = any(v_org_ids);
  delete from wfo.wfo_onboarding_item         where organization_id = any(v_org_ids);
  delete from wfo.wfo_task                    where organization_id = any(v_org_ids);
  delete from wfo.wfo_timesheet               where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_job_history    where organization_id = any(v_org_ids);

  select count(*) into v_rc from wfo.wfo_employee where organization_id = any(v_org_ids);
  v_counts := v_counts || jsonb_build_object('wfo_employee', v_rc);

  -- Break the circular FK before either side can be deleted.
  update wfo.wfo_employee set department_id = null where organization_id = any(v_org_ids);
  update wfo.wfo_department set manager_employee_id = null where organization_id = any(v_org_ids);

  delete from wfo.wfo_employee where organization_id = any(v_org_ids);
  delete from wfo.wfo_department where organization_id = any(v_org_ids);
  delete from wfo.wfo_job_pay_band where organization_id = any(v_org_ids);
  delete from wfo.wfo_job where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_number_counter where organization_id = any(v_org_ids);
  delete from wfo.wfo_project where organization_id = any(v_org_ids);
  delete from wfo.wfo_skill where organization_id = any(v_org_ids);
  delete from wfo.wfo_knowledge_article where organization_id = any(v_org_ids);
  delete from wfo.wfo_requirement where organization_id = any(v_org_ids);

  -- ══ 8. MFIN -- deepest detail lines first, up through ledger documents, up
  --       through master data, up to legal_entity ═══════════════════════════
  select count(*) into v_rc from mfin.ap_invoice where organization_id = any(v_org_ids);
  v_counts := v_counts || jsonb_build_object('mfin_ap_invoice', v_rc);
  select count(*) into v_rc from mfin.ar_invoice where organization_id = any(v_org_ids);
  v_counts := v_counts || jsonb_build_object('mfin_ar_invoice', v_rc);

  delete from mfin.payment_allocation pa using mfin.payment p
    where pa.payment_id = p.id and p.organization_id = any(v_org_ids);
  delete from mfin.receipt_allocation ra using mfin.receipt r
    where ra.receipt_id = r.id and r.organization_id = any(v_org_ids);

  delete from mfin.ap_credit_note_line l using mfin.ap_credit_note n
    where l.ap_credit_note_id = n.id and n.organization_id = any(v_org_ids);
  delete from mfin.ar_credit_note_line l using mfin.ar_credit_note n
    where l.ar_credit_note_id = n.id and n.organization_id = any(v_org_ids);
  delete from mfin.ap_invoice_line l using mfin.ap_invoice i
    where l.ap_invoice_id = i.id and i.organization_id = any(v_org_ids);
  delete from mfin.ar_invoice_line l using mfin.ar_invoice i
    where l.ar_invoice_id = i.id and i.organization_id = any(v_org_ids);
  delete from mfin.journal_entry_line l using mfin.journal_entry j
    where l.journal_entry_id = j.id and j.organization_id = any(v_org_ids);

  delete from mfin.ap_credit_note where organization_id = any(v_org_ids);
  delete from mfin.ar_credit_note where organization_id = any(v_org_ids);
  delete from mfin.payment where organization_id = any(v_org_ids);
  delete from mfin.receipt where organization_id = any(v_org_ids);
  delete from mfin.ap_invoice where organization_id = any(v_org_ids);
  delete from mfin.ar_invoice where organization_id = any(v_org_ids);
  delete from mfin.period_status_event where organization_id = any(v_org_ids);
  delete from mfin.account_period_balance where organization_id = any(v_org_ids);
  delete from mfin.journal_entry where organization_id = any(v_org_ids);

  delete from mfin.project_vendor pv using mfin.project pr
    where pv.project_id = pr.id and pr.organization_id = any(v_org_ids);
  delete from mfin.service_item si using mfin.chart_of_accounts c
    where si.chart_of_accounts_id = c.id and c.organization_id = any(v_org_ids);

  delete from mfin.import_row ir using mfin.import_job ij
    where ir.import_job_id = ij.id and ij.organization_id = any(v_org_ids);
  delete from mfin.import_job where organization_id = any(v_org_ids);

  delete from mfin.document_sequence where organization_id = any(v_org_ids);
  delete from mfin.customer where organization_id = any(v_org_ids);
  delete from mfin.vendor where organization_id = any(v_org_ids);
  delete from mfin.project where organization_id = any(v_org_ids);
  delete from mfin.posting_batch where organization_id = any(v_org_ids);

  delete from mfin.account a using mfin.chart_of_accounts c
    where a.chart_of_accounts_id = c.id and c.organization_id = any(v_org_ids);
  -- fiscal_year has no organization_id of its own -- it hangs off fiscal_calendar.
  delete from mfin.accounting_period ap using mfin.fiscal_year fy, mfin.fiscal_calendar fc
    where ap.fiscal_year_id = fy.id and fy.fiscal_calendar_id = fc.id and fc.organization_id = any(v_org_ids);

  delete from mfin.accounting_book where organization_id = any(v_org_ids);
  delete from mfin.chart_of_accounts where organization_id = any(v_org_ids);
  delete from mfin.fiscal_year fy using mfin.fiscal_calendar fc
    where fy.fiscal_calendar_id = fc.id and fc.organization_id = any(v_org_ids);
  delete from mfin.fiscal_calendar where organization_id = any(v_org_ids);
  delete from mfin.legal_entity_currency lc using mfin.legal_entity le
    where lc.legal_entity_id = le.id and le.organization_id = any(v_org_ids);
  delete from mfin.payment_term where organization_id = any(v_org_ids);

  -- tax_rate has no direct tax_regime_id -- it hangs off tax_category (and,
  -- redundantly, tax_jurisdiction), both of which do.
  delete from mfin.tax_rate tr using mfin.tax_category tc, mfin.tax_regime treg
    where tr.tax_category_id = tc.id and tc.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_category tc using mfin.tax_regime treg
    where tc.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_jurisdiction tj using mfin.tax_regime treg
    where tj.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_regime where organization_id = any(v_org_ids);

  delete from mfin.legal_entity where organization_id = any(v_org_ids);

  -- ══ 9. ADMIN -- RBAC/config rows this subtree owns ════════════════════
  delete from admin.role_interface_privilege where role_id = any(v_role_ids);
  delete from admin.role_application where role_id = any(v_role_ids);
  delete from admin.organization_role where organization_id = any(v_org_ids) or role_id = any(v_role_ids);
  delete from admin.user_role where organization_id = any(v_org_ids);
  select coalesce(array_length(v_role_ids, 1), 0) into v_rc;
  v_counts := v_counts || jsonb_build_object('organization_owned_roles', v_rc);
  delete from admin.role where role_id = any(v_role_ids);

  delete from admin.organization_application where organization_id = any(v_org_ids);
  delete from admin.organization_location where organization_id = any(v_org_ids);
  delete from admin.organization_theme_settings where organization_id = any(v_org_ids);
  delete from admin.themes where organization_id = any(v_org_ids);
  delete from admin.document_link dl using admin.document d
    where dl.document_id = d.id and d.organization_id = any(v_org_ids);
  delete from admin.document where organization_id = any(v_org_ids);
  delete from admin.document_folder where organization_id = any(v_org_ids);
  delete from admin.code_value where organization_id = any(v_org_ids);
  delete from admin.organization_owner_designation where organization_id = any(v_org_ids);
  delete from admin.user_creation_request_assignment where organization_id = any(v_org_ids);
  delete from admin.user_creation_request_status_history ucrsh using admin.user_creation_request ucr
    where ucrsh.user_creation_request_id = ucr.user_creation_request_id and ucr.requested_organization_id = any(v_org_ids);
  delete from admin.user_creation_request where requested_organization_id = any(v_org_ids);

  select coalesce(array_length(v_app_user_ids, 1), 0) into v_rc;
  v_counts := v_counts || jsonb_build_object('app_user', v_rc);

  delete from admin.user_activation_event where app_user_id = any(v_app_user_ids);
  delete from admin.user_invitation where app_user_id = any(v_app_user_ids);
  update admin.user_invitation set created_by_user_id = null where created_by_user_id = any(v_app_user_ids);
  delete from admin.user_context where user_id = any(v_app_user_ids);
  delete from admin.user_organization where organization_id = any(v_org_ids) or user_id = any(v_app_user_ids);

  -- Detach cross-reference audit columns this subtree's app_users may still be
  -- named in, on rows OUTSIDE the subtree (organization_theme_settings.updated_by,
  -- role.created_by/updated_by, role_interface_privilege.created_by/updated_by,
  -- themes.created_by, wfo_*.created_by/updated_by are all RESTRICT/NO ACTION and
  -- nullable) so deleting admin.app_user below does not fail on a row elsewhere.
  update admin.organization set created_by = null where created_by = any(v_app_user_ids);
  update admin.organization set updated_by = null where updated_by = any(v_app_user_ids);
  update admin.organization_theme_settings set updated_by = null where updated_by = any(v_app_user_ids);
  update admin.role set created_by = null where created_by = any(v_app_user_ids);
  update admin.role set updated_by = null where updated_by = any(v_app_user_ids);
  update admin.role_interface_privilege set created_by = null where created_by = any(v_app_user_ids);
  update admin.role_interface_privilege set updated_by = null where updated_by = any(v_app_user_ids);
  update admin.themes set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_department set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_department set updated_by = null where updated_by = any(v_app_user_ids);
  update wfo.wfo_job set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_job set updated_by = null where updated_by = any(v_app_user_ids);
  update wfo.wfo_project set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_project set updated_by = null where updated_by = any(v_app_user_ids);
  update wfo.wfo_skill set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_skill set updated_by = null where updated_by = any(v_app_user_ids);
  update wfo.wfo_knowledge_article set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_knowledge_article set updated_by = null where updated_by = any(v_app_user_ids);
  update wfo.wfo_requirement set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_requirement set updated_by = null where updated_by = any(v_app_user_ids);

  delete from admin.app_user where organization_id = any(v_org_ids);

  -- ══ 10. THE ORGANIZATIONS THEMSELVES -- DEEPEST FIRST ══════════════════
  delete from admin.organization
  where organization_id = any(v_org_ids)
    and organization_id <> p_organization_id;
  delete from admin.organization where organization_id = p_organization_id;

  -- ══ 11. PERMANENT MANIFEST ══════════════════════════════════════════════
  insert into admin.organization_deletion_manifest
    (organization_id, organization_code, organization_name, parent_organization_id,
     actor_user_id, reason, descendant_organization_ids, deletion_counts, auth_cleanup_status)
  values
    (v_org.organization_id, v_org.organization_code, v_org.organization_name, v_org.parent_organization_id,
     v_caller_id, p_reason, v_org_ids, v_counts, '[]'::jsonb)
  returning organization_deletion_manifest_id into v_manifest_id;

  return jsonb_build_object(
    'organization_id', v_org.organization_id,
    'organization_code', v_org.organization_code,
    'organization_name', v_org.organization_name,
    'manifest_id', v_manifest_id,
    'descendant_organization_ids', v_org_ids,
    'auth_user_ids_to_delete', coalesce(v_auth_user_ids, '{}'::uuid[]),
    'counts', v_counts
  );
end;
$$;

alter function admin.fn_delete_organization_cascade(bigint, text, text) owner to postgres;
revoke all on function admin.fn_delete_organization_cascade(bigint, text, text) from public;
grant execute on function admin.fn_delete_organization_cascade(bigint, text, text) to authenticated;


-- ============================================================================
-- PART C.3 -- fn_record_auth_cleanup_result: called by the Edge Function after it
-- has attempted (or been unable to attempt) deleting each auth_user_id from
-- Supabase Auth, so the manifest records the outcome rather than the deletion
-- transaction's success being the only thing anyone can see.
-- ============================================================================
CREATE OR REPLACE FUNCTION admin.fn_record_auth_cleanup_result(
  p_manifest_id bigint,
  p_results jsonb
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = admin, pg_temp
AS $$
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may record deletion cleanup results.';
  end if;
  update admin.organization_deletion_manifest
  set auth_cleanup_status = p_results
  where organization_deletion_manifest_id = p_manifest_id;
  if not found then
    raise exception 'Deletion manifest % was not found.', p_manifest_id;
  end if;
end;
$$;

alter function admin.fn_record_auth_cleanup_result(bigint, jsonb) owner to postgres;
revoke all on function admin.fn_record_auth_cleanup_result(bigint, jsonb) from public;
grant execute on function admin.fn_record_auth_cleanup_result(bigint, jsonb) to authenticated;
