-- ============================================================================
-- Rollback: 20260930210000_organization_lifecycle_status_and_deletion
--
-- Restores fn_effective_interface_privileges, fn_is_confirmed_administrator_in_org,
-- fn_can_access_organization, fn_switch_organization, fn_switch_application, and
-- fn_protect_organization_hierarchy to their exact bodies immediately before this
-- migration (fn_effective_interface_privileges to the 20260930200000 forward body;
-- the other five were untouched by 20260930200000, so to their original bodies).
-- Drops every object this migration added: fn_is_organization_effectively_active,
-- fn_organization_status_impact, fn_set_organization_status,
-- fn_preview_organization_deletion, fn_delete_organization_cascade,
-- fn_record_auth_cleanup_result, admin.organization_status_audit,
-- admin.organization_deletion_manifest, and admin.organization.deletion_pending.
--
-- Does NOT restore any organization, role, app_user, or other row that
-- fn_delete_organization_cascade actually deleted while this migration was live --
-- those are real deletions, not migration state, and this rollback only reverts
-- the SCHEMA and FUNCTION changes. admin.organization_status_audit and
-- admin.organization_deletion_manifest rows are preserved (the tables are dropped,
-- but only after this rollback is deliberately run -- see the deployment order in
-- the accompanying report; if audit history under these tables must survive a
-- rollback, export them first).
-- ============================================================================

DROP FUNCTION IF EXISTS admin.fn_record_auth_cleanup_result(bigint, jsonb);
DROP FUNCTION IF EXISTS admin.fn_delete_organization_cascade(bigint, text, text);
DROP FUNCTION IF EXISTS admin.fn_preview_organization_deletion(bigint);
DROP TABLE IF EXISTS admin.organization_deletion_manifest;
ALTER TABLE admin.organization DROP COLUMN IF EXISTS deletion_pending;

DROP FUNCTION IF EXISTS admin.fn_set_organization_status(bigint, boolean, text);
DROP FUNCTION IF EXISTS admin.fn_organization_status_impact(bigint);
DROP TABLE IF EXISTS admin.organization_status_audit;

DROP FUNCTION IF EXISTS admin.fn_is_organization_effectively_active(bigint);


CREATE OR REPLACE FUNCTION "admin"."fn_protect_organization_hierarchy"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
declare
  v_provider        bigint;
  v_parent_changed  boolean;
  v_old_tenant      bigint;
  v_new_tenant      bigint;
begin
  v_provider       := admin.fn_provider_organization_id();
  v_parent_changed := new.parent_organization_id is distinct from old.parent_organization_id;

  -- ══ 1. PROVIDER PROTECTION ═══════════════════════════════════════════════
  if v_provider is not null and new.organization_id = v_provider then
    if new.parent_organization_id is not null then
      raise exception 'The platform provider organization must remain a root. Reparenting it would revoke every administrator''s authority platform-wide (organization_id %).', v_provider;
    end if;
    if new.status is distinct from true then
      raise exception 'The platform provider organization must remain active. Deactivating it would revoke every administrator''s authority platform-wide (organization_id %).', v_provider;
    end if;
  end if;

  -- Nothing below concerns a row whose parent did not move.
  if not v_parent_changed then
    return new;
  end if;

  -- ══ 2. AUTHORITY -- UNCHANGED BY M-F ═════════════════════════════════════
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
  if not exists (select 1 from admin.organization where organization_id = p_organization_id and status = true) then
    raise exception 'Organization % is unknown or inactive.', p_organization_id;
  end if;

  if admin.fn_is_confirmed_administrator() then
    if not admin.fn_is_confirmed_administrator_in_org(p_organization_id) then
      raise exception 'This organization is inactive or does not exist.';
    end if;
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
              AND o.status = true
        )

        AND (

            admin.fn_is_confirmed_administrator()

            OR

            EXISTS (
                SELECT 1

                FROM admin.user_organization uo

                WHERE uo.user_id =
                    admin.fn_caller_user_id()

                  AND uo.organization_id =
                    p_organization_id

                  AND uo.status = true
            )

        );

$$;


CREATE OR REPLACE FUNCTION "admin"."fn_is_confirmed_administrator_in_org"("p_organization_id" bigint) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select
    admin.fn_is_confirmed_administrator()
    and exists (
      select 1 from admin.organization o
      where o.organization_id = p_organization_id
        and o.status = true
    );
$$;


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
      and (
        cp.privilege_code = 'READ'
        or p_organization_id = admin.fn_provider_organization_id()
      )
  )
  select distinct e.interface_id, e.privilege_id
  from effective e;
$$;
