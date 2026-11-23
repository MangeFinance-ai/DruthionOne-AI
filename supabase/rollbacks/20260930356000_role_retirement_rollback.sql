-- Rollback for 20260930356000_role_retirement.sql
--
-- Drops all four functions. Any role already retired or hard-deleted through them before this
-- rollback runs is left exactly as that operation left it -- retirement/deletion are not
-- themselves reversed (a retired role's deactivated rows are not reactivated; a hard-deleted
-- role's row is not recreated). This only removes the CAPABILITY going forward.

begin;

drop function if exists admin.fn_hard_delete_role(bigint, text);
drop function if exists admin.fn_retire_role(bigint, text);
drop function if exists admin.fn_can_hard_delete_role(bigint);
drop function if exists admin.fn_role_retirement_preview(bigint);

do $postcheck$
begin
  if to_regprocedure('admin.fn_retire_role(bigint,text)') is not null
     or to_regprocedure('admin.fn_hard_delete_role(bigint,text)') is not null
     or to_regprocedure('admin.fn_can_hard_delete_role(bigint)') is not null
     or to_regprocedure('admin.fn_role_retirement_preview(bigint)') is not null then
    raise exception 'Postcondition failed: at least one function survived the rollback.';
  end if;
end $postcheck$;

commit;

notify pgrst, 'reload schema';
