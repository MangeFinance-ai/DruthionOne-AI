-- Rollback for the PROPOSED 20261009150000: restores the exact live function (captured 2026-10-09) and drops the log table. Refuses if the function changed since.
begin;
do $pre$ begin if pg_get_functiondef('admin.fn_cleanup_membership_access()'::regprocedure) !~ 'membership_role_deactivation_log' then raise exception 'ROLLBACK PRECONDITION: the soft-deactivation function is not installed. Nothing was changed.'; end if; end $pre$;
CREATE OR REPLACE FUNCTION admin.fn_cleanup_membership_access()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

DECLARE
    v_auth_user_id uuid;
    v_organization_id bigint;
BEGIN

    IF TG_OP = 'DELETE' THEN

        v_auth_user_id := OLD.auth_user_id;
        v_organization_id := OLD.organization_id;

    ELSE

        v_auth_user_id := NEW.auth_user_id;
        v_organization_id := NEW.organization_id;

    END IF;


    IF TG_OP = 'DELETE'
       OR (
           OLD.status = true
           AND NEW.status = false
       )
    THEN

        DELETE FROM admin.user_role ur
        WHERE ur.auth_user_id = v_auth_user_id
          AND ur.organization_id = v_organization_id;

    END IF;


    RETURN CASE
        WHEN TG_OP = 'DELETE' THEN OLD
        ELSE NEW
    END;

END;
$function$;
drop table app_audit.membership_role_deactivation_log;
notify pgrst, 'reload schema';
commit;
