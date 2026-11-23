-- Druthion One -- STAGE 4b of the admin.app_user decommissioning: access management on Auth UUIDs. (docs/APP-USER-DECOMMISSION-PLAN.md)
--
-- NEW overloads keyed by auth_user_id (the numeric overloads are dropped in the cleanup migration, after the frontend and Edge Functions no longer call them):
--   fn_assign_access(uuid[], bigint[], bigint)                   fn_remove_access(uuid, bigint, bigint)
--   fn_set_user_role_assignment_status(uuid, bigint, bigint, boolean)   fn_set_user_organization_membership_status(uuid, bigint, boolean)
--   fn_can_reset_user_credentials(uuid)
-- Rewritten IN PLACE (same signature): fn_sync_role_holders(bigint), fn_grant_application_admin_access_core(bigint, bigint).
-- Each is the exact live body of its predecessor with asserted edits. Behavioural changes, all deliberate:
--   * user_role rows are written by auth_user_id only (user_id / assigned_by numeric are no longer written) and are DISTINCT per interface -- the old insert wrote one row per
--     role_interface_privilege ROW, which is why production holds 170 duplicate groups;
--   * a per-(user, organization, role) advisory lock closes the concurrent-duplicate gap that 20260930351000 described;
--   * ZERO-GRANT REFUSAL: assigning a role that would grant no interface in the organization (no active grants, or none of its applications provisioned there) raises 23514
--     instead of reporting success;
--   * audit rows carry only the UUID actor/target.
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_is_valid_user_role_assignment(uuid,bigint,bigint,bigint,bigint,bigint)') is null then
    raise exception '20261007140000 requires migration 20261007130000. Nothing was changed.';
  end if;
end $pre$;

CREATE OR REPLACE FUNCTION admin.fn_assign_access(p_auth_user_ids uuid[], p_organization_ids bigint[], p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

DECLARE
    v_user_id uuid;
    v_org_id bigint;
    v_target_auth_user_id uuid;

    v_created_total integer := 0;
    v_skipped_total integer := 0;
    v_row_count integer;

    v_invalid_user_ids uuid[];
    v_invalid_org_ids bigint[];

BEGIN

    IF p_auth_user_ids IS NULL
       OR array_length(p_auth_user_ids, 1) IS NULL
    THEN
        RAISE EXCEPTION
            'At least one user is required.';
    END IF;


    IF p_organization_ids IS NULL
       OR array_length(p_organization_ids, 1) IS NULL
    THEN
        RAISE EXCEPTION
            'At least one organization is required.';
    END IF;


    IF p_role_id IS NULL THEN
        RAISE EXCEPTION
            'A role is required.';
    END IF;


    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION
            'Authentication is required.';
    END IF;

    IF NOT admin.fn_auth_user_is_active(auth.uid()) THEN
        RAISE EXCEPTION
            'No active account was found for the current session.';
    END IF;



    IF NOT EXISTS (
        SELECT 1
        FROM admin.role r
        WHERE r.role_id = p_role_id
          AND r.status = true
    ) THEN

        RAISE EXCEPTION
            'Role % is unknown or inactive.',
            p_role_id;

    END IF;


    IF EXISTS (
        SELECT 1
        FROM admin.role r
        WHERE r.role_id = p_role_id
          AND r.role_code = 'ADMIN'
          AND r.status = true
    )
    AND NOT admin.fn_user_holds_admin_role(auth.uid())
    THEN

        RAISE EXCEPTION
            'Only a confirmed System Administrator may assign the ADMIN role.';

    END IF;


    SELECT array_agg(DISTINCT u)
    INTO v_invalid_user_ids

    FROM unnest(p_auth_user_ids) AS x(u)

    WHERE NOT admin.fn_auth_account_usable(u);


    IF v_invalid_user_ids IS NOT NULL THEN

        RAISE EXCEPTION
            'One or more requested users are invalid or inactive.'
        USING DETAIL =
            jsonb_build_object(
                'rejected_auth_user_ids',
                v_invalid_user_ids
            )::text;

    END IF;


    SELECT array_agg(DISTINCT o)
    INTO v_invalid_org_ids

    FROM unnest(p_organization_ids) AS x(o)

    WHERE NOT EXISTS (
        SELECT 1
        FROM admin.organization org
        WHERE org.organization_id = o
          AND org.status = true
    );


    IF v_invalid_org_ids IS NOT NULL THEN

        RAISE EXCEPTION
            'One or more requested organizations are invalid or inactive.'
        USING DETAIL =
            jsonb_build_object(
                'rejected_organization_ids',
                v_invalid_org_ids
            )::text;

    END IF;


    FOREACH v_org_id IN ARRAY p_organization_ids
    LOOP

        IF NOT (
            (
                admin.fn_is_confirmed_administrator()
                AND admin.fn_organization_has_no_role_holders(v_org_id)
            )

            OR (
                admin.fn_can_access_organization(v_org_id)

                AND admin.fn_has_interface_privilege_in_org(
                    v_org_id,
                    ARRAY[
                        'USER_ROLES',
                        'ACCESS_ASSIGNMENTS',
                        'ACCESS_USER_ASSIGNMENTS'
                    ],
                    'CREATE'
                )
            )
        )
        THEN

            RAISE EXCEPTION
                'You do not have permission to assign access in organization %.',
                v_org_id;

        END IF;


        IF NOT EXISTS (
            SELECT 1

            FROM admin.role r

            WHERE r.role_id = p_role_id
              AND r.role_code = 'ADMIN'
              AND r.organization_id IS NULL
              AND admin.fn_is_confirmed_administrator()
        )
        AND NOT EXISTS (
            SELECT 1

            FROM admin.organization_role oro

            WHERE oro.organization_id = v_org_id
              AND oro.role_id = p_role_id
              AND oro.status = true
        )
        THEN

            RAISE EXCEPTION
                'Role % is not enabled for organization %.',
                p_role_id,
                v_org_id;

        END IF;


        -- A role that would grant NOTHING here must not look like a successful assignment (zero active interface grants, or none provisioned to this organization).
        IF NOT EXISTS (
            SELECT 1 FROM admin.role rr WHERE rr.role_id = p_role_id AND rr.role_code = 'ADMIN' AND rr.organization_id IS NULL
        )
        AND NOT EXISTS (
            SELECT 1
            FROM admin.role_interface_privilege rip
            JOIN admin.application_interface ai ON ai.interface_id = rip.interface_id AND ai.status = true
            JOIN admin.application_module am ON am.module_id = ai.module_id AND am.application_id = ai.application_id AND am.status = true
            JOIN admin.organization_application oa ON oa.organization_id = v_org_id AND oa.application_id = ai.application_id AND oa.status = true
            JOIN admin.role_application ra ON ra.role_id = p_role_id AND ra.application_id = ai.application_id AND ra.status = true
            WHERE rip.role_id = p_role_id AND rip.status = true AND rip.effect = 'ALLOW'
        )
        THEN
            RAISE EXCEPTION 'Role % grants no interface in organization % (it has no active interface grants, or none of its applications is provisioned there); nothing was assigned.',
                p_role_id, v_org_id USING ERRCODE = '23514';
        END IF;

        FOREACH v_user_id IN ARRAY p_auth_user_ids
        LOOP

            v_target_auth_user_id := v_user_id;

            IF NOT EXISTS (
                SELECT 1
                FROM admin.role r
                WHERE r.role_id = p_role_id
                  AND r.role_code = 'ADMIN'
            )
            AND NOT EXISTS (
                SELECT 1

                FROM admin.user_organization uo

                WHERE uo.auth_user_id = v_target_auth_user_id
                  AND uo.organization_id = v_org_id
                  AND uo.status = true
            )
            THEN

                RAISE EXCEPTION
                    'User % is not an active member of organization %.',
                    v_user_id,
                    v_org_id;

            END IF;


            IF EXISTS (
                SELECT 1
                FROM admin.role r
                WHERE r.role_id = p_role_id
                  AND r.role_code = 'ADMIN'
                  AND r.organization_id IS NULL
            )
            THEN

                IF NOT EXISTS (
                    SELECT 1
                    FROM admin.organization o
                    WHERE o.organization_id = v_org_id
                      AND o.organization_id = admin.fn_provider_organization_id()
                      AND o.parent_organization_id IS NULL
                      AND o.status = true
                )
                THEN

                    RAISE EXCEPTION
                        'Global ADMIN may only be anchored to DRUTHION_PLATFORM.';

                END IF;


                IF EXISTS (
                    SELECT 1
                    FROM admin.user_role ur
                    WHERE ur.auth_user_id = v_target_auth_user_id
                      AND ur.role_id = p_role_id
                      AND ur.organization_id = v_org_id
                      AND ur.status = true
                )
                THEN
                    v_skipped_total := v_skipped_total + 1;
                    CONTINUE;
                END IF;


                RAISE EXCEPTION
                    'New global ADMIN anchors must be created through the dedicated Platform Administrator workflow.';

            END IF;


            PERFORM pg_advisory_xact_lock(hashtextextended('admin.user_role:' || v_target_auth_user_id::text || ':' || v_org_id::text || ':' || p_role_id::text, 0));

            INSERT INTO admin.user_role (
                auth_user_id,
                role_id,
                organization_id,
                application_id,
                module_id,
                interface_id,
                status,
                assigned_by_auth_user_id
            )

            SELECT DISTINCT
                v_target_auth_user_id,
                p_role_id,
                v_org_id,
                ai.application_id,
                ai.module_id,
                ai.interface_id,
                true,
                auth.uid()

            FROM admin.role_interface_privilege rip

            JOIN admin.application_interface ai
              ON ai.interface_id = rip.interface_id
             AND ai.status = true

            JOIN admin.application_module am
              ON am.module_id = ai.module_id
             AND am.application_id = ai.application_id
             AND am.status = true

            JOIN admin.application a
              ON a.application_id = ai.application_id
             AND a.status = true

            JOIN admin.organization_application oa
              ON oa.organization_id = v_org_id
             AND oa.application_id = ai.application_id
             AND oa.status = true

            JOIN admin.role_application ra
              ON ra.role_id = p_role_id
             AND ra.application_id = ai.application_id
             AND ra.status = true

            WHERE rip.role_id = p_role_id
              AND rip.status = true
              AND rip.effect = 'ALLOW'

              AND admin.fn_is_valid_user_role_assignment(
                  v_target_auth_user_id,
                  p_role_id,
                  v_org_id,
                  ai.application_id,
                  ai.module_id,
                  ai.interface_id
              )

              AND NOT EXISTS (
                  SELECT 1

                  FROM admin.user_role existing

                  WHERE existing.auth_user_id = v_target_auth_user_id
                    AND existing.organization_id = v_org_id
                    AND existing.role_id = p_role_id
                    AND existing.interface_id = ai.interface_id
                    AND existing.status = true
              );


            GET DIAGNOSTICS
                v_row_count = ROW_COUNT;

            v_created_total :=
                v_created_total + v_row_count;


            SELECT count(*)
            INTO v_row_count

            FROM admin.role_interface_privilege rip

            JOIN admin.application_interface ai
              ON ai.interface_id = rip.interface_id
             AND ai.status = true

            JOIN admin.organization_application oa
              ON oa.organization_id = v_org_id
             AND oa.application_id = ai.application_id
             AND oa.status = true

            JOIN admin.role_application ra
              ON ra.role_id = p_role_id
             AND ra.application_id = ai.application_id
             AND ra.status = true

            WHERE rip.role_id = p_role_id
              AND rip.status = true
              AND rip.effect = 'ALLOW'

              AND EXISTS (
                  SELECT 1

                  FROM admin.user_role existing

                  WHERE existing.auth_user_id = v_target_auth_user_id
                    AND existing.organization_id = v_org_id
                    AND existing.role_id = p_role_id
                    AND existing.interface_id = ai.interface_id
                    AND existing.status = true
              );


            v_skipped_total :=
                v_skipped_total
                + greatest(
                    v_row_count - v_created_total,
                    0
                );

        END LOOP;

    END LOOP;


    RETURN jsonb_build_object(
        'role_id',
        p_role_id,

        'users_processed',
        array_length(p_auth_user_ids, 1),

        'organizations_processed',
        array_length(p_organization_ids, 1),

        'rows_created',
        v_created_total,

        'rows_skipped_existing',
        v_skipped_total
    );

END;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_remove_access(p_auth_user_id uuid, p_organization_id bigint, p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_target_auth_user_id uuid := p_auth_user_id;
  v_previous_roles bigint[];
  v_resulting_roles bigint[];
  v_interface_ids bigint[];
  v_deactivated int := 0;
  v_audit_id bigint;
  v_is_admin_role boolean;
  v_remaining_admins int;
begin
  if p_auth_user_id is null or p_organization_id is null or p_role_id is null then
    raise exception 'A user, an organization, and a role are all required.';
  end if;
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  if not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.';
  end if;
  if not exists (
    select 1
    from admin.user_role ur
    join admin.fn_effective_interface_privileges(auth.uid(), ur.organization_id) fp on true
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    where ur.auth_user_id = auth.uid() and ur.organization_id = p_organization_id and ur.status = true
      and ai.interface_code in ('USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS')
  ) then
    raise exception 'You do not have permission to remove access in organization %.', p_organization_id
      using detail = jsonb_build_object('unauthorized_organization_id', p_organization_id)::text;
  end if;
  select coalesce(array_agg(distinct ur.role_id), '{}') into v_previous_roles
  from admin.user_role ur
  where ur.auth_user_id = v_target_auth_user_id and ur.organization_id = p_organization_id and ur.status = true;
  if not (p_role_id = any(v_previous_roles)) then
    raise exception 'That user holds no active assignment for this role in this organization.'
      using detail = jsonb_build_object('auth_user_id', p_auth_user_id, 'organization_id', p_organization_id, 'role_id', p_role_id)::text;
  end if;
  select (r.role_code = 'ADMIN') into v_is_admin_role
  from admin.role r where r.role_id = p_role_id;
  if v_is_admin_role then
    select count(distinct ur.auth_user_id) into v_remaining_admins
    from admin.user_role ur
    where ur.organization_id = p_organization_id and ur.role_id = p_role_id and ur.status = true
      and ur.auth_user_id <> v_target_auth_user_id
      and admin.fn_auth_user_is_active(ur.auth_user_id);
    if v_remaining_admins = 0 then
      raise exception 'Refusing to remove the last System Administrator in organization % -- no one would be able to grant it back.', p_organization_id
        using detail = jsonb_build_object('organization_id', p_organization_id, 'role_id', p_role_id)::text;
    end if;
  end if;
  select coalesce(array_agg(distinct ur.interface_id), '{}') into v_interface_ids
  from admin.user_role ur
  where ur.auth_user_id = v_target_auth_user_id and ur.organization_id = p_organization_id
    and ur.role_id = p_role_id and ur.status = true;
  update admin.user_role
  set status = false, updated_at = now()
  where auth_user_id = v_target_auth_user_id and organization_id = p_organization_id
    and role_id = p_role_id and status = true;
  get diagnostics v_deactivated = row_count;
  select coalesce(array_agg(distinct ur.role_id), '{}') into v_resulting_roles
  from admin.user_role ur
  where ur.auth_user_id = v_target_auth_user_id and ur.organization_id = p_organization_id and ur.status = true;
  insert into admin.access_change_audit
    (action, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
     previous_role_ids, resulting_role_ids, interface_ids, rows_deactivated)
  values
    ('REMOVE', auth.uid(), v_target_auth_user_id, p_organization_id, p_role_id,
     v_previous_roles, v_resulting_roles, v_interface_ids, v_deactivated)
  returning access_change_audit_id into v_audit_id;
  return jsonb_build_object(
    'ok', true,
    'action', 'REMOVE',
    'audit_reference', v_audit_id,
    'auth_user_id', p_auth_user_id,
    'organization_id', p_organization_id,
    'role_id', p_role_id,
    'affected_table', 'user_role',
    'rows_deactivated', v_deactivated,
    'previous_role_ids', v_previous_roles,
    'resulting_role_ids', v_resulting_roles,
    'interface_ids', v_interface_ids,
    'completed_at', now()
  );
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_set_user_role_assignment_status(p_auth_user_id uuid, p_organization_id bigint, p_role_id bigint, p_status boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_is_global_admin boolean;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if p_auth_user_id is null or p_organization_id is null or p_role_id is null then raise exception 'User, organization, and role are required.'; end if;
  if not admin.fn_can_manage_user_organization(p_organization_id, 'UPDATE') then
    raise exception 'You do not have permission to manage this role assignment.';
  end if;
  select role_code = 'ADMIN' into v_is_global_admin from admin.role where role_id = p_role_id;
  if v_is_global_admin and not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may change an ADMIN assignment.';
  end if;
  if v_is_global_admin and not p_status and (
    select count(distinct auth_user_id) from admin.user_role
    where role_id = p_role_id and status
  ) <= 1 then
    raise exception 'Refusing to deactivate the last active System Administrator.';
  end if;
  if p_status and not exists (
    select 1 from admin.user_organization
    where auth_user_id = p_auth_user_id and organization_id = p_organization_id and status
  ) then
    raise exception 'An active organization membership is required before a role can be activated.';
  end if;
  update admin.user_role set status = p_status
  where auth_user_id = p_auth_user_id and organization_id = p_organization_id and role_id = p_role_id
    and status is distinct from p_status;
  if not found then
    raise exception 'The requested role assignment does not exist or is already in that state.';
  end if;
end
$function$;

CREATE OR REPLACE FUNCTION admin.fn_set_user_organization_membership_status(p_auth_user_id uuid, p_organization_id bigint, p_status boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if p_auth_user_id is null or p_organization_id is null then raise exception 'User and organization are required.'; end if;
  if not admin.fn_can_manage_user_organization(p_organization_id, case when p_status then 'CREATE' else 'UPDATE' end) then
    raise exception 'You do not have permission to manage this organization membership.';
  end if;
  if not admin.fn_auth_account_usable(p_auth_user_id) then
    raise exception 'The selected user is inactive or does not exist.';
  end if;
  if p_status then
    insert into admin.user_organization (auth_user_id, organization_id, is_primary, status)
    values (p_auth_user_id, p_organization_id, false, true)
    on conflict (organization_id, auth_user_id) do update set status = true;
  else
    update admin.user_organization set status = false
    where auth_user_id = p_auth_user_id and organization_id = p_organization_id and status;
    update admin.user_role set status = false
    where auth_user_id = p_auth_user_id and organization_id = p_organization_id and status;
  end if;
end
$function$;

CREATE OR REPLACE FUNCTION admin.fn_sync_role_holders(p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
DECLARE
    v_role_code text;
    v_role_org_id bigint;
    v_added integer := 0;
    v_removed integer := 0;
    v_row_count integer;
    v_users_affected integer := 0;
    v_orgs_affected integer := 0;
    v_holder record;
BEGIN

    IF auth.uid() IS NULL OR NOT admin.fn_auth_user_is_active(auth.uid()) THEN
        RAISE EXCEPTION
            'No active account was found for the current session.';
    END IF;

    SELECT
        r.role_code,
        r.organization_id
    INTO
        v_role_code,
        v_role_org_id
    FROM admin.role r
    WHERE r.role_id = p_role_id
      AND r.status = true;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Role % is unknown or inactive.',
            p_role_id;
    END IF;

    IF v_role_code = 'ADMIN' THEN
        IF NOT admin.fn_is_confirmed_administrator() THEN
            RAISE EXCEPTION
                'Only a confirmed System Administrator may manage ADMIN.';
        END IF;
        RAISE EXCEPTION
            'ADMIN is a global platform role and cannot be synchronized through fn_sync_role_holders().';
    END IF;

    SELECT
        count(DISTINCT ur.auth_user_id),
        count(DISTINCT ur.organization_id)
    INTO
        v_users_affected,
        v_orgs_affected
    FROM admin.user_role ur
    WHERE ur.role_id = p_role_id
      AND ur.status = true;

    IF NOT admin.fn_is_confirmed_administrator() THEN
        IF EXISTS (
            SELECT 1
            FROM (
                SELECT DISTINCT ur.organization_id
                FROM admin.user_role ur
                WHERE ur.role_id = p_role_id
                  AND ur.status = true
            ) affected
            WHERE NOT (
                admin.fn_can_access_organization(
                    affected.organization_id
                )
                AND admin.fn_has_interface_privilege_in_org(
                    affected.organization_id,
                    ARRAY[
                        'ROLE_INTERFACES',
                        'ACCESS_ROLE_PERMISSIONS'
                    ],
                    'UPDATE'
                )
            )
        ) THEN
            RAISE EXCEPTION
                'You do not have permission to synchronize this role in every affected organization.';
        END IF;
    END IF;

    FOR v_holder IN
        SELECT DISTINCT
            ur.auth_user_id,
            ur.organization_id
        FROM admin.user_role ur
        WHERE ur.role_id = p_role_id
    LOOP

        IF NOT admin.fn_auth_user_is_active(v_holder.auth_user_id)
        OR NOT EXISTS (
            SELECT 1
            FROM admin.user_organization uo
            WHERE uo.auth_user_id = v_holder.auth_user_id
              AND uo.organization_id = v_holder.organization_id
              AND uo.status = true
        )
        OR NOT EXISTS (
            SELECT 1
            FROM admin.organization_role oro
            WHERE oro.organization_id = v_holder.organization_id
              AND oro.role_id = p_role_id
              AND oro.status = true
        )
        THEN
            DELETE FROM admin.user_role ur
            WHERE ur.auth_user_id = v_holder.auth_user_id
              AND ur.organization_id = v_holder.organization_id
              AND ur.role_id = p_role_id;
            GET DIAGNOSTICS
                v_row_count = ROW_COUNT;
            v_removed :=
                v_removed + v_row_count;
            CONTINUE;
        END IF;

        INSERT INTO admin.user_role (
            auth_user_id,
            role_id,
            organization_id,
            application_id,
            module_id,
            interface_id,
            status,
            assigned_by_auth_user_id
        )
        SELECT DISTINCT
            v_holder.auth_user_id,
            p_role_id,
            v_holder.organization_id,
            ai.application_id,
            ai.module_id,
            ai.interface_id,
            true,
            auth.uid()
        FROM admin.role_interface_privilege rip
        JOIN admin.application_interface ai
          ON ai.interface_id = rip.interface_id
         AND ai.status = true
        JOIN admin.application_module am
          ON am.module_id = ai.module_id
         AND am.application_id = ai.application_id
         AND am.status = true
        JOIN admin.application a
          ON a.application_id = ai.application_id
         AND a.status = true
        JOIN admin.organization_application oa
          ON oa.organization_id =
             v_holder.organization_id
         AND oa.application_id =
             ai.application_id
         AND oa.status = true
        JOIN admin.role_application ra
          ON ra.role_id = p_role_id
         AND ra.application_id =
             ai.application_id
         AND ra.status = true
        WHERE rip.role_id = p_role_id
          AND rip.status = true
          AND rip.effect = 'ALLOW'
          AND admin.fn_is_valid_user_role_assignment(
              v_holder.auth_user_id,
              p_role_id,
              v_holder.organization_id,
              ai.application_id,
              ai.module_id,
              ai.interface_id
          )
          AND NOT EXISTS (
              SELECT 1
              FROM admin.user_role existing
              WHERE existing.auth_user_id =
                    v_holder.auth_user_id
                AND existing.organization_id =
                    v_holder.organization_id
                AND existing.role_id =
                    p_role_id
                AND existing.interface_id =
                    ai.interface_id
                AND existing.status = true
          );

        GET DIAGNOSTICS
            v_row_count = ROW_COUNT;
        v_added :=
            v_added + v_row_count;

        DELETE FROM admin.user_role ur
        WHERE ur.auth_user_id =
              v_holder.auth_user_id
          AND ur.organization_id =
              v_holder.organization_id
          AND ur.role_id =
              p_role_id
          AND NOT admin.fn_is_valid_user_role_assignment(
              ur.auth_user_id,
              ur.role_id,
              ur.organization_id,
              ur.application_id,
              ur.module_id,
              ur.interface_id
          );

        GET DIAGNOSTICS
            v_row_count = ROW_COUNT;
        v_removed :=
            v_removed + v_row_count;
    END LOOP;

    RETURN jsonb_build_object(
        'role_id',
        p_role_id,
        'rows_added',
        v_added,
        'rows_removed',
        v_removed,
        'users_affected',
        COALESCE(v_users_affected, 0),
        'organizations_affected',
        COALESCE(v_orgs_affected, 0)
    );
END;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_grant_application_admin_access_core(p_organization_id bigint, p_application_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_role_code text;
  v_role_id bigint;
  v_org_admin_ids uuid[];
  v_assign_result jsonb;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  if not (
    admin.fn_is_confirmed_administrator()
    or admin.fn_can_create_organization(
         (select o.parent_organization_id from admin.organization o where o.organization_id = p_organization_id)
       )
  ) then
    raise exception 'You are not authorized to grant application administrator access in organization %.', p_organization_id;
  end if;
  if not exists (
    select 1 from admin.organization_application oa
    where oa.organization_id = p_organization_id and oa.application_id = p_application_id and oa.status = true
  ) then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'Application is not actively provisioned to this organization.');
  end if;
  select a.default_admin_role_code into v_role_code from admin.application a where a.application_id = p_application_id;
  if v_role_code is null then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'No administrator role is configured for this application.');
  end if;
  select role_id into v_role_id from admin.role where role_code = v_role_code and organization_id is null and status = true;
  if v_role_id is null then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'The configured administrator role template is missing or inactive.');
  end if;
  insert into admin.organization_role (organization_id, role_id, status)
  select p_organization_id, v_role_id, true
  where not exists (select 1 from admin.organization_role where organization_id = p_organization_id and role_id = v_role_id);
  select array_agg(distinct ur.auth_user_id) into v_org_admin_ids
  from admin.user_role ur
  join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
  join admin.user_organization uo
    on uo.auth_user_id = ur.auth_user_id and uo.organization_id = ur.organization_id and uo.status = true
  where ur.organization_id = p_organization_id and ur.status = true
    and admin.fn_auth_user_is_active(ur.auth_user_id);
  if v_org_admin_ids is null or array_length(v_org_admin_ids, 1) is null then
    return jsonb_build_object('admin_role_id', v_role_id, 'org_admins_granted', 0, 'note', 'No active Organization Admin was found for this organization yet.');
  end if;
  v_assign_result := admin.fn_assign_access(v_org_admin_ids, ARRAY[p_organization_id], v_role_id);
  if coalesce((v_assign_result ->> 'rows_created')::int, 0) > 0 then
    insert into admin.access_change_audit
      (action, actor_auth_user_id, organization_id, role_id, previous_role_ids, resulting_role_ids, rows_created)
    values
      ('ASSIGN', auth.uid(), p_organization_id, v_role_id, '{}', ARRAY[v_role_id], (v_assign_result ->> 'rows_created')::int);
  end if;
  return jsonb_build_object(
    'admin_role_id', v_role_id,
    'org_admins_granted', array_length(v_org_admin_ids, 1),
    'assign_result', v_assign_result
  );
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_can_reset_user_credentials(p_target_auth_user_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'wfo', 'pg_temp'
AS $function$
declare
  v_caller uuid := auth.uid();
  v_target uuid := p_target_auth_user_id;
  v_home   bigint;
  v_org    bigint;
  v_more   boolean := false;
begin
  if v_caller is null or p_target_auth_user_id is null then
    return false;
  end if;
  if not admin.fn_auth_user_is_active(v_caller) then
    return false;
  end if;
  -- The target's home organization: its primary active membership, else its employee record's organization.
  select coalesce(
           (select uo.organization_id from admin.user_organization uo where uo.auth_user_id = v_target and uo.status = true order by uo.is_primary desc, uo.created_at limit 1),
           (select e.organization_id from wfo.wfo_employee e where e.auth_user_id = v_target order by e.created_at limit 1))
    into v_home;
  if v_target is null or v_home is null then
    return false;
  end if;
  if v_target = v_caller then
    return false;
  end if;
  if not admin.fn_can_manage_user_organization(v_home, 'UPDATE') then
    return false;
  end if;
  for v_org in
    select v_home
    union
    select ur.organization_id from admin.user_role ur
     where ur.auth_user_id = v_target and ur.status = true and ur.organization_id is not null
    union
    select uo.organization_id from admin.user_organization uo
     where uo.auth_user_id = v_target and uo.status = true and uo.organization_id is not null
  loop
    if exists (
      select 1
      from admin.fn_effective_interface_privileges(v_target, v_org) t
      where not exists (
        select 1
        from admin.fn_effective_interface_privileges(v_caller, v_org) c
        where c.interface_id = t.interface_id and c.privilege_id = t.privilege_id
      )
    ) then
      return false;
    end if;
    if not v_more and exists (
      select 1
      from admin.fn_effective_interface_privileges(v_caller, v_org) c
      where not exists (
        select 1
        from admin.fn_effective_interface_privileges(v_target, v_org) t
        where t.interface_id = c.interface_id and t.privilege_id = c.privilege_id
      )
    ) then
      v_more := true;
    end if;
  end loop;
  return v_more;
end;
$function$;

do $post$
begin
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'admin'
             and p.oid in ('admin.fn_assign_access(uuid[],bigint[],bigint)'::regprocedure, 'admin.fn_remove_access(uuid,bigint,bigint)'::regprocedure,
                           'admin.fn_set_user_role_assignment_status(uuid,bigint,bigint,boolean)'::regprocedure, 'admin.fn_set_user_organization_membership_status(uuid,bigint,boolean)'::regprocedure,
                           'admin.fn_sync_role_holders(bigint)'::regprocedure, 'admin.fn_grant_application_admin_access_core(bigint,bigint)'::regprocedure,
                           'admin.fn_can_reset_user_credentials(uuid)'::regprocedure)
             and (p.prosrc ~ 'app_user' or p.prosrc ~ 'fn_legacy_user_id_for' or p.prosrc ~ 'fn_caller_user_id')) then
    raise exception '20261007140000 post-condition failed: a rewritten function still references the legacy identity.';
  end if;
end $post$;

-- ACL: the new overloads are callable by signed-in users exactly like their predecessors (each authorizes the CALLER itself).
revoke all on function admin.fn_assign_access(uuid[], bigint[], bigint), admin.fn_remove_access(uuid, bigint, bigint),
  admin.fn_set_user_role_assignment_status(uuid, bigint, bigint, boolean), admin.fn_set_user_organization_membership_status(uuid, bigint, boolean),
  admin.fn_can_reset_user_credentials(uuid) from public, anon;
grant execute on function admin.fn_assign_access(uuid[], bigint[], bigint), admin.fn_remove_access(uuid, bigint, bigint),
  admin.fn_set_user_role_assignment_status(uuid, bigint, bigint, boolean), admin.fn_set_user_organization_membership_status(uuid, bigint, boolean),
  admin.fn_can_reset_user_credentials(uuid) to authenticated;

commit;
notify pgrst, 'reload schema';
