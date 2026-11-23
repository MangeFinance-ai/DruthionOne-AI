-- Rollback for 20260930240000_credential_reset_authorization.sql.
--
-- Drops the one function that migration introduces. It replaces nothing, so there is no prior definition to
-- restore and nothing else to reverse; no data is touched.
--
-- ⚠️ ORDER MATTERS WITH THE EDGE FUNCTION. The set-user-password Edge Function in this repository calls
-- admin.fn_can_reset_user_credentials before doing anything else and treats an error or a false as "not
-- authorized". If that Edge Function is deployed and this rollback runs, EVERY password reset is refused
-- (fail closed) until the function is restored or the previous Edge Function version is redeployed. Redeploy
-- the previous Edge Function version FIRST, then run this rollback. The previous Edge Function version is the
-- one whose only check is fn_can_manage_user_organization on the target's home organization -- i.e. the
-- privilege-escalation hole this migration exists to close; rolling back deliberately re-opens it.
--
-- Safe to run when the migration was never applied (IF EXISTS).

begin;

drop function if exists admin.fn_can_reset_user_credentials(bigint);

do $$
begin
  if to_regprocedure('admin.fn_can_reset_user_credentials(bigint)') is not null then
    raise exception 'Rollback post-condition failed: admin.fn_can_reset_user_credentials still exists.';
  end if;
end $$;

commit;
