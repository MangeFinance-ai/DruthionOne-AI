-- Rollback for 20260929100100_effective_application_full_ancestor_ceiling.sql
--
-- Restores the tenant-root-only ceiling: the exact body captured live from
-- ftvphmlllttgtpmmgzvp immediately before 20260929100100 was written.
--
-- ⚠️ RUNNING THIS REOPENS THE FAIL-OPEN. Under the restored body, revoking an application at an
--    intermediate organization does NOT revoke it from that organization's own descendants --
--    only the leaf's row and the tenant root's row are consulted. That is the defect
--    20260929100100 exists to close, so only run this if the fix itself needs backing out.

begin;

set local check_function_bodies = off;

CREATE OR REPLACE FUNCTION admin.fn_effective_organization_application(p_organization_id bigint, p_application_id bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_provider bigint;
  v_root     bigint;
begin
  -- ══ 0. FAIL CLOSED ON ANYTHING UNRESOLVABLE ══════════════════════════════
  -- ⚠️ EVERY EXIT FROM THIS FUNCTION IS false EXCEPT THE THREE NAMED GRANTS BELOW.
  --    It answers one question — "may this organization actually use this
  --    application right now" — and a caller that cannot get a clear yes gets no.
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
  -- ⚠️ THIS CONDITION IS NOT IN THE M-H SPECIFICATION AND IS ADDED DELIBERATELY.
  --    M-F explicitly permits deactivating an ordinary tenant organization, and the
  --    M-H model says a revoked entitlement must make effective access false. An
  --    organization that has been switched off is the same kind of revocation: if
  --    only its own provisioning row were consulted, a deactivated customer would
  --    keep every application it held. That is a fail-open, so it is closed here.
  --    Remove this block if the intended semantics really are "deactivated
  --    organizations retain entitlement" — but say so explicitly, because the
  --    default reading of "fail closed" is this one.
  if not exists (
    select 1 from admin.organization o
    where o.organization_id = p_organization_id and o.status = true
  ) then
    return false;
  end if;

  -- ══ 3. THE ORGANIZATION'S OWN RAW ROW MUST BE ACTIVE ═════════════════════
  -- ⚠️ RAW AND EFFECTIVE ARE DIFFERENT THINGS, AND THIS IS THE ONLY PLACE THE RAW
  --    ROW IS CONSULTED. Everything below narrows it further; nothing below can
  --    grant entitlement a raw row does not already carry. A descendant whose own
  --    row is inactive is not entitled no matter what its tenant root holds.
  if not exists (
    select 1 from admin.organization_application oa
    where oa.organization_id = p_organization_id
      and oa.application_id  = p_application_id
      and oa.status = true
  ) then
    return false;
  end if;

  -- ══ 4. POSITION IN THE CANONICAL HIERARCHY ═══════════════════════════════
  -- ⚠️ RESOLVED THROUGH admin.fn_provider_organization_id() AND
  --    admin.fn_tenant_root_organization_id(), NEVER organization_code. The M-E
  --    boundary removed string identity from authority; nothing here reintroduces it.
  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    -- No canonical provider means no canonical hierarchy to reason about.
    return false;
  end if;

  -- 4a. The provider holds the catalog. Its own active row is sufficient; there is
  --     no ceiling above it.
  if p_organization_id = v_provider then
    return true;
  end if;

  v_root := admin.fn_tenant_root_organization_id(p_organization_id);

  -- 4b. Not connected to the provider's hierarchy at all — an organization created
  --     outside it, or inside an orphaned subtree. Fail closed rather than invent a
  --     tenant for it, exactly as M-F's trigger refuses to invent one.
  if v_root is null then
    return false;
  end if;

  -- 4c. A tenant root IS its own ceiling. Its entitlement comes from the provider,
  --     which is an authorization question settled by RLS, not a structural one.
  if v_root = p_organization_id then
    return true;
  end if;

  -- ══ 5. DESCENDANT: BOUNDED BY ITS TENANT ROOT ════════════════════════════
  -- ⚠️ THE CEILING IS THE TENANT ROOT, NOT THE PARENT, AND THERE IS NO WALK UP THE
  --    CHAIN. A three-deep descendant is bounded by the same row a one-deep sibling
  --    is. Arbitrary ancestor inheritance would let an intermediate organization
  --    become a second, invisible ceiling.
  --
  -- ⚠️ THIS IS WHAT MAKES REVOCATION IMMEDIATE. Nothing cascades when a tenant root's
  --    row is switched off: the descendant's raw row stays exactly where it was, and
  --    this SELECT starts returning false on the very next call. Raw provisioning is
  --    preserved as history; effective entitlement is recomputed every time.
  return exists (
    select 1 from admin.organization_application root_oa
    where root_oa.organization_id = v_root
      and root_oa.application_id  = p_application_id
      and root_oa.status = true
  );
end;
$function$
;

revoke all on function admin.fn_effective_organization_application(bigint, bigint) from public;
grant execute on function admin.fn_effective_organization_application(bigint, bigint) to authenticated;

commit;

notify pgrst, 'reload schema';
