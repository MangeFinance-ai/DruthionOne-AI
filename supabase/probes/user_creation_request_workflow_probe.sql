-- Druthion One -- live probe for the user_creation_request workflow
-- (20260926160000_restore_user_creation_request_functions.sql).
--
-- Read-only / non-destructive: every block that writes runs inside begin;...rollback; and never
-- commits. Run with `psql "$DATABASE_URL" -f supabase/probes/user_creation_request_workflow_probe.sql`
-- against a specific project, substituting the auth_user_ids below for real seeded identities:
--   ORG_A_OWNER_AUTH_ID  -- an Organization Owner with USER_CREATION_REQUESTS:CREATE in org 8
--   PLATFORM_ROOT_AUTH_ID -- the confirmed administrator anchored to Druthion Platform Operations
--
-- ============================================================================
-- PART 1 -- Deployment check. Fails loudly (not silently, like a missing-function 404 would)
-- if this exact defect regresses -- a new schema-split, a rename, or a dropped grant.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date)') is null then
    raise exception 'DEPLOYMENT PROBE FAILED: admin.fn_submit_user_creation_request is not deployed with the expected signature.';
  end if;
  if to_regprocedure('admin.fn_approve_user_creation_request(bigint)') is null then
    raise exception 'DEPLOYMENT PROBE FAILED: admin.fn_approve_user_creation_request is not deployed.';
  end if;
  if to_regprocedure('admin.fn_reject_user_creation_request(bigint, text)') is null then
    raise exception 'DEPLOYMENT PROBE FAILED: admin.fn_reject_user_creation_request is not deployed.';
  end if;
  if to_regprocedure('admin.fn_provision_app_user_from_request(bigint)') is null then
    raise exception 'DEPLOYMENT PROBE FAILED: admin.fn_provision_app_user_from_request is not deployed.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date)', 'EXECUTE') then
    raise exception 'DEPLOYMENT PROBE FAILED: authenticated cannot execute fn_submit_user_creation_request.';
  end if;
  if not has_table_privilege('authenticated', 'admin.user_creation_request', 'SELECT') then
    raise exception 'DEPLOYMENT PROBE FAILED: authenticated cannot select admin.user_creation_request.';
  end if;
  if (select count(*) from pg_policies where schemaname = 'admin' and tablename = 'user_creation_request') = 0 then
    raise exception 'DEPLOYMENT PROBE FAILED: admin.user_creation_request has RLS enabled with zero policies (blocks all reads).';
  end if;
  raise notice 'PART 1 PASSED: all four functions deployed under admin with expected privileges.';
end $$;

-- ============================================================================
-- PART 2 -- Positive: an Organization Owner submits a request for their OWN organization.
-- ============================================================================
begin;
select set_config('request.jwt.claims', json_build_object('sub', 'ORG_A_OWNER_AUTH_ID', 'role', 'authenticated')::text, true);
set local role authenticated;
do $$
declare
  v_status text;
begin
  select status into v_status from admin.fn_submit_user_creation_request(
    8, null, null, 'Probe', 'PositiveOwnOrg', 'Probe PositiveOwnOrg',
    'probe.positive.ownorg@example.test', null, null, null, null, null
  );
  if v_status <> 'Submitted' then
    raise exception 'PART 2 FAILED: expected status Submitted, got %.', v_status;
  end if;
  raise notice 'PART 2 PASSED: own-organization submission succeeded (status=%).', v_status;
end $$;
rollback;

-- ============================================================================
-- PART 3 -- Negative: the same Organization Owner attempts to submit for a DIFFERENT
-- organization (cross-tenant escalation). Must be rejected, not silently scoped.
-- ============================================================================
begin;
select set_config('request.jwt.claims', json_build_object('sub', 'ORG_A_OWNER_AUTH_ID', 'role', 'authenticated')::text, true);
set local role authenticated;
do $$
begin
  perform admin.fn_submit_user_creation_request(
    9, null, null, 'Probe', 'CrossOrg', 'Probe CrossOrg',
    'probe.crossorg@example.test', null, null, null, null, null
  );
  raise exception 'PART 3 FAILED: cross-organization submission should have been rejected but succeeded.';
exception
  when others then
    if sqlerrm !~* 'permission' then
      raise exception 'PART 3 FAILED: rejected for the wrong reason: %', sqlerrm;
    end if;
    raise notice 'PART 3 PASSED: cross-organization submission correctly rejected (%).', sqlerrm;
end $$;
rollback;

-- ============================================================================
-- PART 4 -- Negative: Platform Root attempts to submit a request naming an ordinary customer
-- organization. Must be rejected -- Platform Root may not create ordinary customer users.
-- ============================================================================
begin;
select set_config('request.jwt.claims', json_build_object('sub', 'PLATFORM_ROOT_AUTH_ID', 'role', 'authenticated')::text, true);
set local role authenticated;
do $$
begin
  perform admin.fn_submit_user_creation_request(
    8, null, null, 'Probe', 'RootIntoCustomer', 'Probe RootIntoCustomer',
    'probe.rootintocustomer@example.test', null, null, null, null, null
  );
  raise exception 'PART 4 FAILED: Platform Root submitting into a customer organization should have been rejected but succeeded.';
exception
  when others then
    if sqlerrm !~* 'permission' then
      raise exception 'PART 4 FAILED: rejected for the wrong reason: %', sqlerrm;
    end if;
    raise notice 'PART 4 PASSED: Platform Root correctly rejected for a customer organization (%).', sqlerrm;
end $$;
rollback;

-- ============================================================================
-- PART 5 -- Positive: Platform Root submits, approves, and provisions a request for THEIR OWN
-- organization (Druthion Platform Operations) -- the one case section 1 of the confirmed
-- product model explicitly allows.
-- ============================================================================
begin;
select set_config('request.jwt.claims', json_build_object('sub', 'PLATFORM_ROOT_AUTH_ID', 'role', 'authenticated')::text, true);
set local role authenticated;
do $$
declare
  v_request_id bigint;
  v_approved_status text;
  v_provision jsonb;
begin
  select user_creation_request_id into v_request_id from admin.fn_submit_user_creation_request(
    7, null, null, 'Probe', 'FullCycle', 'Probe FullCycle',
    'probe.fullcycle@example.test', 'probe.fullcycle.work@example.test', null, null, null, null
  );
  select status into v_approved_status from admin.fn_approve_user_creation_request(v_request_id);
  if v_approved_status <> 'Approved' then
    raise exception 'PART 5 FAILED: expected status Approved, got %.', v_approved_status;
  end if;
  select admin.fn_provision_app_user_from_request(v_request_id) into v_provision;
  if not (v_provision ? 'app_user_id') then
    raise exception 'PART 5 FAILED: provision result did not include app_user_id: %', v_provision;
  end if;
  if not exists (select 1 from admin.app_user where user_id = (v_provision->>'app_user_id')::bigint and user_code is not null) then
    raise exception 'PART 5 FAILED: provisioned app_user is missing its required user_code.';
  end if;
  raise notice 'PART 5 PASSED: submit -> approve -> provision succeeded end to end (%).', v_provision;
end $$;
rollback;
