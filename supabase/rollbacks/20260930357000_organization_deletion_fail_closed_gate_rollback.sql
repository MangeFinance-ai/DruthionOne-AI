-- Rollback for 20260930357000_organization_deletion_fail_closed_gate.sql
--
-- Drops both new functions. admin.fn_preview_organization_deletion and
-- admin.fn_delete_organization_cascade were never modified by the forward migration, so nothing
-- about them needs restoring.

begin;

drop function if exists admin.fn_request_organization_deletion(bigint, text, text, boolean);
drop function if exists admin.fn_organization_deletion_impact(bigint);

do $postcheck$
begin
  if to_regprocedure('admin.fn_request_organization_deletion(bigint,text,text,boolean)') is not null
     or to_regprocedure('admin.fn_organization_deletion_impact(bigint)') is not null then
    raise exception 'Postcondition failed: at least one function survived the rollback.';
  end if;
end $postcheck$;

commit;

notify pgrst, 'reload schema';
