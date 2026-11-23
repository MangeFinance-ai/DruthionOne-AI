-- Druthion One -- guarded environment reset: reduce the platform to only the provider organization
-- and one preserved administrator. See docs/ROOT-RESET-PLAN.md for the full design, the safety
-- requirement -> implementation table, and the verification list this script's own postcheck
-- enforces.
--
-- ⚠️ NOT RUN. Written and syntax-checked only, per this story's own explicit instruction not to
--    execute the reset. Run by hand (`supabase db query --linked -f supabase/RESET-TO-PROVIDER-ROOT.sql`),
--    never automated, exactly like every other procedure in supabase/RUNBOOK.md.
--
-- PREREQUISITE: 20260930357000 (admin.fn_request_organization_deletion, admin.fn_organization_deletion_impact)
-- must be live. This script does not apply it.
--
-- WHAT THIS DOES: reuses admin.fn_organization_deletion_impact / admin.fn_request_organization_deletion
-- / admin.fn_delete_organization_cascade (already-reviewed primitives -- see the plan doc) for every
-- top-level tenant organization, then sweeps orphaned test Auth identities. Refuses outright unless
-- p_confirmation below is changed to the exact phrase. A dry run (the default) previews every
-- candidate and makes NO changes.

begin;

do $reset$
declare
  -- ⚠️ CHANGE THIS LINE, AND ONLY THIS LINE, TO ACTUALLY RUN THE RESET.
  p_confirmation constant text := 'PREVIEW ONLY';
  p_preserved_email constant text := 'admin@druthion.com';
  p_reason constant text := 'Clean-environment reset to provider root after persona testing.';

  v_provider bigint;
  v_preserved_auth uuid;
  v_preserved_count int;
  v_caller_role_check boolean;
  v_org record;
  v_impact jsonb;
  v_deleted int := 0;
  v_skipped int := 0;
  v_identity record;
  v_identities_removed int := 0;
begin
  ------------------------------------------------------------------------------------------------
  -- STEP 0 -- resolve the provider and the preserved administrator DYNAMICALLY. Refuse on
  -- anything but exactly one match for each.
  ------------------------------------------------------------------------------------------------
  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'RESET REFUSED: admin.fn_provider_organization_id() returned null. The provider organization must be resolvable before anything else runs.';
  end if;

  select count(*) into v_preserved_count from auth.users where lower(email) = lower(p_preserved_email);
  if v_preserved_count <> 1 then
    raise exception 'RESET REFUSED: expected exactly one auth.users row for %, found %.', p_preserved_email, v_preserved_count;
  end if;
  select id into v_preserved_auth from auth.users where lower(email) = lower(p_preserved_email);

  if not admin.fn_user_holds_admin_role(v_preserved_auth) then
    raise exception 'RESET REFUSED: % does not currently hold the global ADMIN role -- resolving the WRONG identity as "preserved" would be worse than refusing to run.', p_preserved_email;
  end if;

  raise notice 'Provider organization: %. Preserved administrator: % (%).', v_provider, p_preserved_email, v_preserved_auth;

  ------------------------------------------------------------------------------------------------
  -- STEP 1 -- preview every top-level tenant. ALWAYS runs, confirmation phrase or not, so an
  -- operator sees exactly what would happen before deciding to flip it live.
  ------------------------------------------------------------------------------------------------
  raise notice '-- Candidate organizations (top-level tenants of the provider) --';
  for v_org in
    select organization_id, organization_name from admin.organization
    where parent_organization_id = v_provider and organization_id <> v_provider
    order by organization_id
  loop
    if v_org.organization_id = v_provider then
      raise exception 'RESET REFUSED: the provider organization appeared in the candidate set. Aborting -- this should be structurally impossible.';
    end if;

    v_impact := admin.fn_organization_deletion_impact(v_org.organization_id);
    raise notice 'org % (%): descendants=%, memberships=%, role_assignments=%, business_data_rows=%, safe_to_cascade_delete=%',
      v_org.organization_id, v_org.organization_name,
      v_impact ->> 'descendant_count', v_impact ->> 'membership_count', v_impact ->> 'role_assignment_count',
      v_impact ->> 'business_data_row_count', v_impact ->> 'safe_to_cascade_delete';

    if p_confirmation <> 'PERMANENTLY RESET TO PROVIDER ROOT' then
      continue; -- preview only -- no deletion below runs without the exact phrase.
    end if;

    if (v_impact ->> 'safe_to_cascade_delete')::boolean then
      -- ⚠️ Runs AS the preserved administrator, at provider-root context -- exactly what
      -- fn_request_organization_deletion's own gate requires, and the only identity this script
      -- ever acts as.
      perform set_config('request.jwt.claims', jsonb_build_object('sub', v_preserved_auth, 'role', 'authenticated')::text, true);
      perform set_config('role', 'authenticated', true);
      perform admin.fn_request_organization_deletion(v_org.organization_id, p_confirmation, p_reason, false);
      perform set_config('role', 'none', true);
      v_deleted := v_deleted + 1;
    else
      raise notice '  -> SKIPPED (requires an explicit decision): % business/transactional row(s) in this subtree. See docs/ROOT-RESET-PLAN.md "Requires an explicit decision".', v_impact ->> 'business_data_row_count';
      v_skipped := v_skipped + 1;
    end if;
  end loop;

  if p_confirmation <> 'PERMANENTLY RESET TO PROVIDER ROOT' then
    raise notice 'DRY RUN ONLY -- p_confirmation was not the exact phrase. No organization was deleted, no identity was removed. Review the preview above, then edit p_confirmation to actually run this.';
    raise exception 'Dry run complete -- rolling back (nothing was ever going to be committed by a preview).';
  end if;

  raise notice 'Organizations deleted: %. Organizations skipped (business data present): %.', v_deleted, v_skipped;

  ------------------------------------------------------------------------------------------------
  -- STEP 2 -- orphaned test Auth identity sweep. Runs only after every organization above that
  -- COULD be removed, has been. Never the preserved administrator; never an identity that still
  -- has any dependent row anywhere.
  ------------------------------------------------------------------------------------------------
  for v_identity in
    select u.id, u.email from auth.users u
    where u.id <> v_preserved_auth
      and not exists (select 1 from admin.app_user au where au.auth_user_id = u.id)
      and not exists (select 1 from admin.user_organization uo where uo.auth_user_id = u.id)
      and not exists (select 1 from admin.user_role ur where ur.auth_user_id = u.id)
      and not exists (select 1 from wfo.wfo_employee e where e.auth_user_id = u.id)
    order by u.id
  loop
    delete from auth.users where id = v_identity.id;
    v_identities_removed := v_identities_removed + 1;
    raise notice 'Removed orphaned Auth identity: % (%)', v_identity.email, v_identity.id;
  end loop;
  raise notice 'Orphaned Auth identities removed: %.', v_identities_removed;

  ------------------------------------------------------------------------------------------------
  -- STEP 3 -- postconditions. Any failure here rolls back the ENTIRE transaction, including every
  -- fn_request_organization_deletion call and the identity sweep above.
  ------------------------------------------------------------------------------------------------
  if (select count(*) from auth.users) <> 1 then
    raise exception 'POSTCONDITION FAILED: expected exactly one auth.users row (the preserved administrator) to remain, found %. Rolling back.', (select count(*) from auth.users);
  end if;
  if not (select status from admin.organization where organization_id = v_provider) then
    raise exception 'POSTCONDITION FAILED: the provider organization is not active. Rolling back.';
  end if;
  if (select count(*) from admin.organization where organization_id <> v_provider) <> 0 then
    raise exception 'POSTCONDITION FAILED: an organization other than the provider still exists. Rolling back.';
  end if;
  if (select count(*) from wfo.wfo_employee where auth_user_id = v_preserved_auth and organization_id = v_provider) <> 1 then
    raise exception 'POSTCONDITION FAILED: expected exactly one root employee record. Rolling back.';
  end if;
  if (select count(*) from admin.user_organization where auth_user_id = v_preserved_auth and organization_id = v_provider and status = true) <> 1 then
    raise exception 'POSTCONDITION FAILED: expected exactly one active root membership. Rolling back.';
  end if;
  if not admin.fn_user_holds_admin_role(v_preserved_auth) then
    raise exception 'POSTCONDITION FAILED: the preserved administrator no longer holds ADMIN. Rolling back.';
  end if;
  if exists (select 1 from admin.user_organization uo where not exists (select 1 from admin.organization o where o.organization_id = uo.organization_id)) then
    raise exception 'POSTCONDITION FAILED: an orphaned user_organization row references a deleted organization. Rolling back.';
  end if;

  raise notice 'RESET COMPLETE. Provider organization %, preserved administrator % (%), % tenant organization(s) removed, % skipped for explicit review, % orphaned identity(ies) removed.',
    v_provider, p_preserved_email, v_preserved_auth, v_deleted, v_skipped, v_identities_removed;
end $reset$;

commit;
