-- Rollback for 20260930354000_organization_role_enablement.sql
--
-- Drops both new functions. This REOPENS the gap: no write path to admin.organization_role would
-- remain, and no non-ADMIN role could be newly enabled for an organization that did not already
-- receive it at onboarding time. Run only if the forward migration itself is being reverted.
--
-- Nothing else is reversed on purpose: any organization_role row this function's enable path
-- created or reactivated is left as-is -- it is now indistinguishable from one created any other
-- way, and removing it here could silently take away access fn_assign_access already granted on
-- top of it. Cleaning up any such row is a separate, deliberate, reviewed operation.

begin;

drop function if exists admin.fn_enable_role_for_organization(bigint, bigint);
drop function if exists admin.fn_disable_role_for_organization(bigint, bigint);

do $postcheck$
begin
  if to_regprocedure('admin.fn_enable_role_for_organization(bigint,bigint)') is not null
     or to_regprocedure('admin.fn_disable_role_for_organization(bigint,bigint)') is not null then
    raise exception 'Postcondition failed: at least one function survived the rollback.';
  end if;
end $postcheck$;

commit;

notify pgrst, 'reload schema';
