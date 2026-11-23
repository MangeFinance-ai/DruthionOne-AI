-- Druthion One -- the application-entitlement ceiling becomes the FULL ancestor chain, not the
-- tenant root alone.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- fn_effective_organization_application currently bounds a descendant by its TENANT ROOT only,
-- and says so explicitly in its own step 5 comment: "THE CEILING IS THE TENANT ROOT, NOT THE
-- PARENT, AND THERE IS NO WALK UP THE CHAIN."
--
-- That is a fail-open in a tree more than two deep. With
--   DRUTHI-ROOT (provider) -> Apple (tenant root) -> Apple India -> Apple India South
-- revoking MFIN at Apple India leaves Apple India South entitled, because the only rows
-- consulted are the leaf's own and the tenant root's. The intermediate organization is skipped
-- entirely -- so an administrator who revokes an application from a sub-tenant does not actually
-- revoke it from anything beneath that sub-tenant.
--
-- The old comment defends this as preventing "a second, invisible ceiling". That reasoning is
-- inverted: an ancestor that holds an application is not a ceiling anyone has to discover, it is
-- the organization that granted the subtree its access in the first place. What is genuinely
-- invisible is the current behaviour -- a revocation that appears to succeed and changes nothing
-- two levels down.
--
-- ⚠️ THIS IS STRICTLY NARROWING. Every organization this function returned false for still gets
--    false; some that got true now get false. It cannot grant entitlement that did not exist,
--    because it only ADDS conjuncts to a check that already required the leaf's own row and the
--    tenant root's row. Steps 0-4 are reproduced verbatim from the live body.
--
-- ⚠️ THE WALK REUSES fn_tenant_root_organization_id's PATTERN, NOT A NEW TRAVERSAL: same upward
--    recursion, same provider sentinel, same 64-deep bound, same visited-array cycle guard. The
--    difference is what it returns -- every ancestor strictly between the subject and the
--    provider, inclusive of the tenant root, instead of just the last one.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260929100100_effective_application_full_ancestor_ceiling_rollback.sql

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_effective_organization_application(bigint, bigint)') is null then
    raise exception 'admin.fn_effective_organization_application(bigint, bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'admin.fn_provider_organization_id() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_tenant_root_organization_id(bigint)') is null then
    raise exception 'admin.fn_tenant_root_organization_id(bigint) does not exist. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- The function.
-- ============================================================================
create or replace function admin.fn_effective_organization_application(p_organization_id bigint, p_application_id bigint)
returns boolean
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_provider        bigint;
  v_root            bigint;
  v_ancestors       bigint[];
  v_entitled        integer;
begin
  -- ══ 0. FAIL CLOSED ON ANYTHING UNRESOLVABLE ══════════════════════════════
  -- ⚠️ EVERY EXIT FROM THIS FUNCTION IS false EXCEPT THE NAMED GRANTS BELOW.
  if p_organization_id is null or p_application_id is null then
    return false;
  end if;

  -- ══ 1. THE GLOBAL APPLICATION MUST BE ACTIVE ═════════════════════════════
  -- Provisioning rows outlive the catalog. A row pointing at a retired application
  -- is history, not entitlement.
  if not exists (
    select 1 from admin.application a
    where a.application_id = p_application_id and a.status = true
  ) then
    return false;
  end if;

  -- ══ 2. THE ORGANIZATION ITSELF MUST BE ACTIVE ════════════════════════════
  -- An organization that has been switched off is a revocation like any other.
  if not exists (
    select 1 from admin.organization o
    where o.organization_id = p_organization_id and o.status = true
  ) then
    return false;
  end if;

  -- ══ 3. THE ORGANIZATION'S OWN RAW ROW MUST BE ACTIVE ═════════════════════
  -- ⚠️ RAW AND EFFECTIVE ARE DIFFERENT THINGS. Nothing below can grant entitlement
  --    a raw row does not already carry; everything below only narrows it.
  if not exists (
    select 1 from admin.organization_application oa
    where oa.organization_id = p_organization_id
      and oa.application_id  = p_application_id
      and oa.status = true
  ) then
    return false;
  end if;

  -- ══ 4. POSITION IN THE CANONICAL HIERARCHY ═══════════════════════════════
  -- ⚠️ RESOLVED STRUCTURALLY, NEVER BY organization_code.
  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    return false;
  end if;

  -- 4a. The provider holds the catalog. There is no ceiling above it.
  if p_organization_id = v_provider then
    return true;
  end if;

  v_root := admin.fn_tenant_root_organization_id(p_organization_id);

  -- 4b. Not connected to the provider's hierarchy at all. Fail closed rather than
  --     invent a tenant for it.
  if v_root is null then
    return false;
  end if;

  -- 4c. A tenant root IS its own ceiling -- there is no ancestor between it and the
  --     provider, so step 5's chain would be empty. Its entitlement comes from the
  --     provider, which is an authorization question settled by RLS, not a structural one.
  if v_root = p_organization_id then
    return true;
  end if;

  -- ══ 5. DESCENDANT: BOUNDED BY EVERY ANCESTOR, NOT JUST THE TENANT ROOT ═══
  -- ⚠️ THIS IS THE CHANGE. The previous body checked the tenant root's row alone, so an
  --    intermediate organization's revocation had no effect on anything beneath it --
  --    "revoke MFIN at Apple" left Apple India entitled whenever Apple was not itself the
  --    tenant root. Every ancestor strictly above the subject and strictly below the
  --    provider must now hold an active row, the tenant root included.
  --
  -- ⚠️ STILL NO CASCADE, AND THAT IS STILL THE POINT. Nothing is written when an ancestor
  --    is switched off: raw provisioning rows stay exactly where they are as history, and
  --    this function starts returning false on the very next call. Effective entitlement is
  --    recomputed every time, never stored.
  with recursive chain as (
    -- Start at the subject's PARENT: the subject's own row was settled in step 3.
    select o.parent_organization_id as organization_id,
           1                        as depth,
           array[o.organization_id] as visited
    from admin.organization o
    where o.organization_id = p_organization_id
      and o.parent_organization_id is not null
      and o.parent_organization_id <> v_provider
    union all
    select parent.parent_organization_id,
           c.depth + 1,
           array_append(c.visited, parent.organization_id)
    from chain c
    join admin.organization parent
      on parent.organization_id = c.organization_id
    where c.depth < 64
      and parent.parent_organization_id is not null
      and parent.parent_organization_id <> v_provider
      and not (parent.parent_organization_id = any (c.visited))
  )
  select array_agg(distinct c.organization_id)
  into v_ancestors
  from chain c
  where c.organization_id is not null;

  -- A descendant whose tenant root is not itself must have at least one ancestor below the
  -- provider. An empty chain means the hierarchy changed under us -- fail closed.
  if v_ancestors is null or array_length(v_ancestors, 1) is null then
    return false;
  end if;

  -- Every ancestor must be active AND hold an active row for this application. Counting the
  -- satisfied ones and comparing to the chain length is what makes this an AND across the whole
  -- chain rather than an EXISTS over any of it.
  select count(*)
  into v_entitled
  from unnest(v_ancestors) as a(organization_id)
  where exists (
    select 1
    from admin.organization o
    join admin.organization_application oa
      on oa.organization_id = o.organization_id
     and oa.application_id  = p_application_id
     and oa.status = true
    where o.organization_id = a.organization_id
      and o.status = true
  );

  return v_entitled = array_length(v_ancestors, 1);
end;
$function$;

revoke all on function admin.fn_effective_organization_application(bigint, bigint) from public;
grant execute on function admin.fn_effective_organization_application(bigint, bigint) to authenticated;

-- ============================================================================
-- PART 2 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_sig constant text := 'admin.fn_effective_organization_application(bigint, bigint)';
  v_provider bigint;
begin
  if to_regprocedure(v_sig) is null then
    raise exception 'POST-CONDITION FAILED: the function was not created.';
  end if;
  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute it.';
  end if;

  -- Fail-closed arguments still fail closed.
  if admin.fn_effective_organization_application(null, 2) then
    raise exception 'POST-CONDITION FAILED: a null organization returned true.';
  end if;
  if admin.fn_effective_organization_application(2, null) then
    raise exception 'POST-CONDITION FAILED: a null application returned true.';
  end if;

  -- The provider is still unbounded by anything above it.
  v_provider := admin.fn_provider_organization_id();
  if v_provider is not null
     and exists (select 1 from admin.organization_application where organization_id = v_provider and application_id = 2 and status = true)
     and not admin.fn_effective_organization_application(v_provider, 2) then
    raise exception 'POST-CONDITION FAILED: the provider lost entitlement to an application it holds.';
  end if;

  raise notice 'fn_effective_organization_application now enforces the full ancestor chain.';
end $$;

commit;

notify pgrst, 'reload schema';
