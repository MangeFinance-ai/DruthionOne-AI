-- Rollback for 20260916120000_user_creation_request.sql
--
-- ============================================================================
-- ⚠️ THIS ROLLBACK DROPS admin.user_creation_request AND EVERY ROW IN
--    IT -- every request, approval, rejection reason and provisioning link is
--    permanently lost. app_user rows already created by a Provisioned request
--    are NOT touched or removed; only the request record that led to them.
-- ============================================================================
--
-- Drops the USER_CREATION_REQUESTS interface registration, the four workflow
-- functions, the table (RLS policy and indexes go with it), and the
-- updated_at trigger/function.
--
-- Idempotent: re-running after a successful rollback is a no-op.

begin;

do $$
begin
  raise warning '';
  raise warning '================================================================';
  raise warning 'DROPPING admin.user_creation_request AND ALL ITS ROWS.';
  raise warning 'Every open/approved/rejected/provisioned request record is lost.';
  raise warning 'App users already created from a Provisioned request are kept.';
  raise warning '================================================================';
  raise warning '';
end $$;

-- ============================================================================
-- PART 1 -- Interface registration.
-- ============================================================================
delete from admin.application_interface where interface_code = 'USER_CREATION_REQUESTS';

-- ============================================================================
-- PART 2 -- Workflow functions.
-- ============================================================================
drop function if exists admin.fn_provision_app_user_from_request(bigint);
drop function if exists admin.fn_reject_user_creation_request(bigint, text);
drop function if exists admin.fn_approve_user_creation_request(bigint);
drop function if exists admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date);

-- ============================================================================
-- PART 3 -- Table (RLS policy, indexes, and the updated_at trigger all drop
-- with it), then its trigger function.
-- ============================================================================
drop table if exists admin.user_creation_request;
drop function if exists admin.fn_user_creation_request_touch_updated_at();

-- ============================================================================
-- PART 4 -- Prove the revert landed.
-- ============================================================================
do $$
begin
  if to_regclass('admin.user_creation_request') is not null then
    raise exception 'FAIL: admin.user_creation_request still exists.';
  end if;
  if to_regprocedure('admin.fn_provision_app_user_from_request(bigint)') is not null then
    raise exception 'FAIL: fn_provision_app_user_from_request(bigint) still exists.';
  end if;
  if exists (select 1 from admin.application_interface where interface_code = 'USER_CREATION_REQUESTS') then
    raise exception 'FAIL: USER_CREATION_REQUESTS interface still registered.';
  end if;

  raise notice 'Rolled back. user_creation_request, its functions, and the USER_CREATION_REQUESTS interface are gone.';
end $$;

commit;

notify pgrst, 'reload schema';
