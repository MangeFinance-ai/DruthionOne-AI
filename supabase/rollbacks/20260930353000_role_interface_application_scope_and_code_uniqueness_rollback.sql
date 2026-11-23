-- Rollback for 20260930353000_role_interface_application_scope_and_code_uniqueness.sql
--
-- Restores admin.fn_is_valid_role_interface to its exact pre-image body (no cross-application
-- guard) and drops the role_code_normalized_unique index. This REOPENS both gaps the forward
-- migration closed -- run only if the forward migration itself is being reverted, never as a
-- routine operation.

begin;

do $preflight$
begin
  if to_regprocedure('admin.fn_is_valid_role_interface(bigint,bigint)') is null then
    raise exception 'admin.fn_is_valid_role_interface(bigint,bigint) not found. Nothing was changed.';
  end if;
end $preflight$;

CREATE OR REPLACE FUNCTION admin.fn_is_valid_role_interface(p_role_id bigint, p_interface_id bigint) RETURNS boolean
    LANGUAGE sql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'admin', 'pg_temp'
AS $function$

    SELECT
        p_role_id IS NOT NULL
        AND p_interface_id IS NOT NULL

        AND EXISTS (
            SELECT 1

            FROM admin.role r

            JOIN admin.application_interface ai
              ON ai.interface_id = p_interface_id
             AND ai.status = true

            JOIN admin.application_module am
              ON am.module_id = ai.module_id
             AND am.application_id = ai.application_id
             AND am.status = true

            JOIN admin.application a
              ON a.application_id = ai.application_id
             AND a.status = true

            WHERE r.role_id = p_role_id
              AND r.status = true

              AND (

                  -- --------------------------------------------------
                  -- Global/system role.
                  --
                  -- Structural validity only.
                  -- Mutation authorization is Platform Root only and
                  -- is enforced separately.
                  -- --------------------------------------------------

                  r.organization_id IS NULL

                  OR

                  -- --------------------------------------------------
                  -- Organization-owned role.
                  -- Application must be provisioned to that org.
                  -- Role must also be authorized for application.
                  -- --------------------------------------------------

                  (
                      r.organization_id IS NOT NULL

                      AND EXISTS (
                          SELECT 1

                          FROM admin.organization_application oa

                          WHERE oa.organization_id =
                                r.organization_id

                            AND oa.application_id =
                                ai.application_id

                            AND oa.status = true
                      )

                      AND EXISTS (
                          SELECT 1

                          FROM admin.role_application ra

                          WHERE ra.role_id = r.role_id
                            AND ra.application_id =
                                ai.application_id
                            AND ra.status = true
                      )
                  )
              )
        );

$function$;

comment on function admin.fn_is_valid_role_interface(bigint, bigint) is
  'Pre-20260930353000 body restored by rollback. WARNING: this reopens the cross-application interface gap -- a role (global or organization-owned) can once again be validated against an interface belonging to a different application than its own.';

drop index if exists admin.role_code_normalized_unique;

do $postcheck$
declare
  v_src text;
begin
  select prosrc into v_src from pg_proc where oid = to_regprocedure('admin.fn_is_valid_role_interface(bigint,bigint)');
  if v_src like '%ai.application_id = r.application_id%' then
    raise exception 'Postcondition failed: the application-scope guard is still present after rollback. Rolling back the rollback.';
  end if;
  if exists (select 1 from pg_indexes where schemaname = 'admin' and tablename = 'role' and indexname = 'role_code_normalized_unique') then
    raise exception 'Postcondition failed: role_code_normalized_unique still exists after rollback. Rolling back the rollback.';
  end if;
  raise notice 'Rollback postcondition passed: pre-image body restored, unique index dropped.';
end $postcheck$;

commit;
