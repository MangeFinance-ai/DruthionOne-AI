-- Rollback for 20260913210000_fix_organization_application_authorization.sql
--
-- ============================================================================
-- ⚠️ THIS ROLLBACK REOPENS THE HOLE 20260913190000 CLOSED BY REVOKING EXECUTE.
-- ============================================================================
-- It drops the four organization_application policies, disables RLS on that
-- table again, and revokes `authenticated` EXECUTE on
-- fn_save_organization_application -- returning the schema to exactly the
-- state 20260913190000 left it in: the function exists, nobody but
-- service_role/postgres can call it, and the Organization Applications admin
-- screen is disabled.
--
-- It does NOT restore the function to a pre-20260913190000 state, because that
-- migration changed no function body -- only grants -- and this rollback
-- undoes only what its forward migration added.
--
-- If the problem is a legitimate administrator being refused, that is a bug in
-- the policies' predicate, and the fix is a forward migration that corrects it
-- -- not this file.
--
-- Idempotent: re-running after a successful rollback is a no-op.

begin;

do $$
begin
  raise warning '';
  raise warning '================================================================';
  raise warning 'REVERTING organization_application TO NO RLS, NO POLICIES.';
  raise warning 'authenticated EXECUTE on fn_save_organization_application IS';
  raise warning 'REVOKED AGAIN. The Organization Applications admin screen will';
  raise warning 'fail every save until this migration is re-applied.';
  raise warning '================================================================';
  raise warning '';
end $$;

-- ============================================================================
-- PART 1 -- Revoke EXECUTE, before dropping the policies that authorized it.
-- ============================================================================
do $$
begin
  if to_regprocedure(
    'admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb)'
  ) is not null then
    revoke execute on function admin.fn_save_organization_application(
      uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb
    ) from authenticated;
  end if;
end $$;

-- ============================================================================
-- PART 2 -- Drop the four policies and disable RLS.
-- ============================================================================
drop policy if exists organization_application_select on admin.organization_application;
drop policy if exists organization_application_insert on admin.organization_application;
drop policy if exists organization_application_update on admin.organization_application;
drop policy if exists organization_application_delete on admin.organization_application;

alter table admin.organization_application disable row level security;

-- ============================================================================
-- PART 3 -- Prove the revert landed.
-- ============================================================================
do $$
declare
  v_count int;
  v_sig constant text := 'admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb)';
begin
  select count(*) into v_count from pg_policies
  where schemaname = 'admin' and tablename = 'organization_application';
  if v_count <> 0 then
    raise exception 'FAIL: % polic(y/ies) still present on organization_application.', v_count;
  end if;

  if (select relrowsecurity from pg_class where oid = 'admin.organization_application'::regclass) then
    raise exception 'FAIL: RLS is still enabled on organization_application.';
  end if;

  if to_regprocedure(v_sig) is not null and has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'FAIL: authenticated can still execute fn_save_organization_application.';
  end if;

  raise notice 'Rolled back. organization_application has no RLS and no policies; authenticated EXECUTE on fn_save_organization_application is revoked again.';
end $$;

commit;

notify pgrst, 'reload schema';
