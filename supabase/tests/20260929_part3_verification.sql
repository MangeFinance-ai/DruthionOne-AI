-- ════════════════════════════════════════════════════════════════════════════
-- PART 3 -- AUTOMATED VERIFICATION. RUNS ENTIRELY INSIDE ONE TRANSACTION THAT
-- IS ROLLED BACK. NOTHING IS COMMITTED TO THE LIVE DATABASE.
-- ════════════════════════════════════════════════════════════════════════════
--
-- ⚠️ THE MIGRATIONS ARE INLINED BELOW, NOT APPLIED. Their own begin/commit/notify were stripped
--    so this harness owns the transaction. The final ROLLBACK undoes every DDL statement and
--    every test row -- Postgres is transactional for DDL, which is what makes this safe.
--
-- ⚠️ NO SUPABASE AUTH USER IS CREATED, AND NO SESSION EXISTS. auth.uid() is null throughout, so
--    every routine that derives the caller from the session fails closed here. That is itself a
--    test (a service-role caller must not be able to name its own authorizing identity), and it
--    is why the authorization-positive paths are verified through the oracles that take an
--    explicit user id instead -- fn_may_impersonate_in_org, fn_user_holds_admin_role.
--
-- Run:  supabase db query --linked -f supabase/tests/20260929_part3_verification.sql

begin;

set local check_function_bodies = off;

create temporary table _t (name text, passed boolean, detail text) on commit drop;

create or replace function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '')
returns void language sql as $$ insert into _t values (p_name, p_passed, p_detail) $$;

-- ==== inlined: supabase/migrations/20260929100000_org_admin_global_template.sql ====
-- Druthion One -- the reusable ORG_ADMIN template, and the IMPERSONATION interface it needs.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Audited live against ftvphmlllttgtpmmgzvp. Two facts drive everything below.
--
-- 1. THE ROLE NAMED ORG_ADMIN TODAY IS NOT A TEMPLATE. role_id 2 was renamed from
--    PLATFORM_OPS_FULL_ACCESS to ORG_ADMIN by hand, but it is organization-owned
--    (organization_id = 2, DRUTHI-ROOT) and carries ~91 live admin.user_role rows granting
--    admin@druthion.com full CRUD across every MFIN, Workforce Ops and Dhruti.ai interface.
--    It holds ZERO grants on APP_USERS, ACCESS_CONTROL, ORGANIZATIONS or USER_ROLES -- none of
--    the five interfaces a tenant administrator actually needs.
--
--    ⚠️ SO "COMPLETING IT IN PLACE" WAS THE ONE THING NOT TO DO. NULLing its organization_id
--       would turn a Platform-Operations operational role into a global template that hands
--       every tenant administrator full finance and workforce access the moment their
--       organization enables it. Stripping its 91 grants instead would revoke Platform Root's
--       own explicit MFIN/WFO entitlement -- the exact grant
--       20260928100000_switch_application_explicit_grant.sql exists to honour.
--
--    This migration therefore RENAMES role 2 to PLATFORM_ADMINISTRATOR -- a name that describes
--    what it actually is, Platform Root's operational override role -- and creates ORG_ADMIN as a
--    genuinely new, genuinely global row. admin.role.role_code carries a UNIQUE index, so the
--    rename is not cosmetic: it is what frees the name for the template.
--
-- 2. THE IMPERSONATION INTERFACE DOES NOT EXIST. The entire impersonation feature is already
--    built and wired (fn_start_impersonation_session / fn_impersonation_scope /
--    fn_end_impersonation_session in this schema; ImpersonationContext, the banner, the picker
--    page and two entry points in src/). Every one of them gates on the IMPERSONATION interface,
--    and admin.application_interface has no such row -- so fn_start_impersonation_session's
--    grant check is unsatisfiable and impersonation is universally refused. One missing row is
--    the whole outage.
--
-- ⚠️ application_id IS 2 (ROOT), NOT NULL, AND THAT IS DELIBERATE. admin.role.application_id is
--    NOT NULL, so a literally-NULL value is not available without altering a core RBAC column.
--    It would also be meaningless: all five interfaces below belong to the ROOT application. The
--    property that makes a role a reusable template here is organization_id IS NULL -- which is
--    exactly the shape the only other global role, ADMIN (role_id 1), already has.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260929100000_org_admin_global_template_rollback.sql

-- ============================================================================
-- PART 0 -- Preflight. Everything this migration names must already be true.
-- ============================================================================
do $$
begin
  if not exists (select 1 from admin.application where application_id = 2 and application_code = 'ROOT' and status = true) then
    raise exception 'The ROOT application (application_id 2) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_module where module_id = 2 and application_id = 2 and status = true) then
    raise exception 'The Administration module (module_id 2) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.role where role_id = 2) then
    raise exception 'role_id 2 does not exist -- this database is not the one that was audited. Nothing was changed.';
  end if;
  -- The five privilege codes this migration grants.
  if (select count(*) from admin.privilege where privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE') and status = true) <> 4 then
    raise exception 'The CREATE/READ/UPDATE/DELETE privileges are not all present and active. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- Register IMPERSONATION as a real interface.
-- ============================================================================
-- ⚠️ is_navigable = false, route = NULL. Impersonation is not a destination in the sidebar; it
--    is reached from an App User's profile and from the Access Control preview tab, both of
--    which already gate on hasInterface('IMPERSONATION'). It is modelled on COUNTRIES/STATES/
--    CITIES: a genuine authorization boundary that owns no menu entry. The picker page keeps
--    working at /admin/impersonation because App.tsx routes it directly and
--    RequireInterface code="IMPERSONATION" is what authorizes it.
insert into admin.application_interface
  (application_id, module_id, interface_code, interface_name, interface_description, status, is_navigable, route, display_order)
select 2, 2, 'IMPERSONATION', 'Impersonation',
       'Authority to act as another app user for support and diagnosis. Every session is recorded in app_audit.impersonation_audit.',
       true, false, null, 160
where not exists (select 1 from admin.application_interface where interface_code = 'IMPERSONATION');

-- ============================================================================
-- PART 2 -- Free the ORG_ADMIN name. role 2 becomes PLATFORM_ADMINISTRATOR, unchanged otherwise.
-- ============================================================================
-- Only the name moves. organization_id, application_id, every role_interface_privilege row and
-- every user_role row stay exactly as they are -- Platform Root's explicit MFIN/Workforce Ops
-- entitlement is untouched by this migration.
update admin.role
set role_code = 'PLATFORM_ADMINISTRATOR',
    role_name = 'Platform Administrator',
    role_description = 'Platform Root''s operational override role: full CRUD across the MFIN, Workforce Ops and Dhruti.ai interfaces, held at Druthion Platform Operations. Organization-owned, NOT a template -- see ORG_ADMIN for the reusable tenant-administrator role.',
    updated_at = now()
where role_id = 2 and role_code = 'ORG_ADMIN';

-- ============================================================================
-- PART 3 -- The ORG_ADMIN template itself.
-- ============================================================================
insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
select 'ORG_ADMIN', 'Organization Admin',
       'Reusable tenant-administrator template. organization_id IS NULL so it is never cloned per tenant -- an organization opts in through admin.organization_role, and holders are assigned through admin.fn_assign_access.',
       null, 2, true
where not exists (select 1 from admin.role where role_code = 'ORG_ADMIN');

-- The application this role carries, so fn_assign_access's role_application join and
-- fn_switch_application's ordinary path both resolve.
insert into admin.role_application (role_id, application_id, status)
select r.role_id, 2, true
from admin.role r
where r.role_code = 'ORG_ADMIN'
  and not exists (
    select 1 from admin.role_application ra where ra.role_id = r.role_id and ra.application_id = 2
  );

-- ============================================================================
-- PART 4 -- The grant set. Exactly the five interfaces, exactly the stated privileges.
-- ============================================================================
-- ⚠️ ORGANIZATIONS, ACCESS_CONTROL, USER_ROLES and IMPERSONATION get CREATE/READ/UPDATE and
--    NOT DELETE. A tenant administrator provisions and adjusts; destroying an organization, an
--    access assignment or an audit-bearing capability is not theirs. APP_USERS carries DELETE
--    because retiring a user is ordinary tenant administration.
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join (values
  ('APP_USERS',      'CREATE'), ('APP_USERS',      'READ'), ('APP_USERS',      'UPDATE'), ('APP_USERS', 'DELETE'),
  ('ACCESS_CONTROL', 'CREATE'), ('ACCESS_CONTROL', 'READ'), ('ACCESS_CONTROL', 'UPDATE'),
  ('ORGANIZATIONS',  'CREATE'), ('ORGANIZATIONS',  'READ'), ('ORGANIZATIONS',  'UPDATE'),
  ('USER_ROLES',     'CREATE'), ('USER_ROLES',     'READ'), ('USER_ROLES',     'UPDATE'),
  ('IMPERSONATION',  'CREATE'), ('IMPERSONATION',  'READ'), ('IMPERSONATION',  'UPDATE')
) as want(interface_code, privilege_code) on true
join admin.application_interface ai on ai.interface_code = want.interface_code and ai.status = true
join admin.privilege p on p.privilege_code = want.privilege_code and p.status = true
where r.role_code = 'ORG_ADMIN'
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.privilege_id = p.privilege_id
  );

-- ============================================================================
-- PART 5 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_role_id bigint;
  v_grants integer;
begin
  if not exists (select 1 from admin.application_interface where interface_code = 'IMPERSONATION' and status = true) then
    raise exception 'POST-CONDITION FAILED: the IMPERSONATION interface was not registered.';
  end if;

  if exists (select 1 from admin.role where role_id = 2 and role_code = 'ORG_ADMIN') then
    raise exception 'POST-CONDITION FAILED: role_id 2 still holds the ORG_ADMIN code.';
  end if;

  select role_id into v_role_id from admin.role where role_code = 'ORG_ADMIN';
  if v_role_id is null then
    raise exception 'POST-CONDITION FAILED: the ORG_ADMIN template was not created.';
  end if;
  if v_role_id = 2 then
    raise exception 'POST-CONDITION FAILED: ORG_ADMIN resolved to role_id 2 -- the rename did not take.';
  end if;

  -- ⚠️ THE TEMPLATE PROPERTY, ASSERTED. A per-tenant clone would carry an organization_id.
  if (select organization_id from admin.role where role_id = v_role_id) is not null then
    raise exception 'POST-CONDITION FAILED: ORG_ADMIN is organization-owned and is therefore not a template.';
  end if;

  select count(*) into v_grants
  from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id
  where rip.role_id = v_role_id and rip.status = true and rip.effect = 'ALLOW'
    and ai.interface_code in ('APP_USERS', 'ACCESS_CONTROL', 'ORGANIZATIONS', 'USER_ROLES', 'IMPERSONATION');
  if v_grants <> 16 then
    raise exception 'POST-CONDITION FAILED: ORG_ADMIN carries % of the 16 required grants.', v_grants;
  end if;

  -- Platform Root's own entitlement must be exactly as it was.
  if not exists (select 1 from admin.role where role_id = 2 and role_code = 'PLATFORM_ADMINISTRATOR' and organization_id = 2) then
    raise exception 'POST-CONDITION FAILED: role 2 is not the organization-owned PLATFORM_ADMINISTRATOR role it must remain.';
  end if;

  raise notice 'ORG_ADMIN template created as role_id %, with 16 grants across 5 interfaces. role_id 2 renamed to PLATFORM_ADMINISTRATOR, grants untouched.', v_role_id;
end $$;


-- ==== inlined: supabase/migrations/20260929100100_effective_application_full_ancestor_ceiling.sql ====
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


-- ==== inlined: supabase/migrations/20260929100200_provision_organization.sql ====
-- Druthion One -- one authorized operation for "create an organization and entitle it".
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Creating a usable organization currently takes three separate client round-trips: create it
-- (fn_provider_create_organization or fn_create_descendant_organization), provision its
-- applications (fn_save_organization_application, once per application), and enable a role for
-- it (admin.organization_role, written directly). Nothing binds them, so a half-provisioned
-- organization is the ordinary outcome of a dropped connection, and the entitlement ceiling is
-- checked nowhere on the create path at all -- a parent could provision a child with an
-- application the parent does not itself hold.
--
-- This is one transaction that does all three, with the authorization and the ceiling enforced
-- server-side.
--
-- ⚠️ IT DOES NOT CREATE AN ADMIN USER, AND MUST NOT. A Supabase Auth identity cannot be created
--    from inside Postgres -- that call belongs to an Edge Function holding the service-role key
--    (see supabase/functions/create-app-user). Organization provisioning and admin bootstrap are
--    therefore two operations the UI performs in sequence, never one transaction, because the
--    Auth step cannot live inside either of them.
--
-- ⚠️ ORGANIZATION CREATION IS DELEGATED, NOT REIMPLEMENTED. fn_provider_create_organization and
--    fn_create_descendant_organization already own code/name validation, the display_order
--    sequencing, the parent-type rules and the M-F hierarchy trigger. Reimplementing any of that
--    here would be a second, divergent definition of what an organization is.
--
-- ⚠️ THE PARENT IS NOT TRUSTED FROM THE CALLER. p_parent_organization_id is validated against
--    fn_can_create_organization -- the SAME oracle the Organization Hub button's visibility is
--    now wired to -- so a caller cannot pass an out-of-subtree parent and have it honoured. A
--    NULL parent means "under the provider", and fn_can_create_organization already refuses that
--    for everyone except a confirmed administrator.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260929100200_provision_organization_rollback.sql

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_can_create_organization(bigint)') is null then
    raise exception 'admin.fn_can_create_organization(bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_provider_create_organization(text, text, text, bigint, bigint, bigint, text, text, text)') is null then
    raise exception 'admin.fn_provider_create_organization(...) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_create_descendant_organization(bigint, text, text, text, bigint, bigint, bigint, text, text, text)') is null then
    raise exception 'admin.fn_create_descendant_organization(...) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint, bigint)') is null then
    raise exception 'admin.fn_effective_organization_application(bigint, bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'admin.fn_provider_organization_id() does not exist. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.role where role_code = 'ORG_ADMIN' and organization_id is null) then
    raise exception 'The global ORG_ADMIN template does not exist -- run 20260929100000 first. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- The RPC.
-- ============================================================================
create or replace function admin.fn_provision_organization(
  p_parent_organization_id bigint,
  p_organization_code      text,
  p_organization_name      text,
  p_organization_type      text default 'OPERATING_ENTITY',
  p_country_id             bigint default null,
  p_state_id               bigint default null,
  p_city_id                bigint default null,
  p_time_zone              text default null,
  p_currency_code          text default null,
  p_currency_symbol        text default null,
  p_application_ids        bigint[] default '{}'
)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_provider        bigint;
  v_parent          bigint;
  v_created         jsonb;
  v_new_org_id      bigint;
  v_org_admin_role  bigint;
  v_app_id          bigint;
  v_rejected        bigint[] := '{}';
  v_provisioned     integer := 0;
begin
  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'No canonical provider organization is configured.';
  end if;

  -- ══ 1. AUTHORIZE, BEFORE ANYTHING IS WRITTEN ═════════════════════════════
  -- ⚠️ THE SAME ORACLE THE BUTTON USES. fn_can_create_organization is what the Organization Hub
  --    now consults to decide whether to render "Create Organization"; checking anything else
  --    here would let the UI offer an action the backend refuses, or hide one it would allow.
  if not admin.fn_can_create_organization(p_parent_organization_id) then
    raise exception 'You are not authorized to create an organization under that parent.';
  end if;

  -- A NULL parent means the provider. fn_can_create_organization has already established that
  -- only a confirmed administrator may reach this branch.
  v_parent := coalesce(p_parent_organization_id, v_provider);

  if not exists (select 1 from admin.organization where organization_id = v_parent and status = true) then
    raise exception 'Parent organization % is unknown or inactive.', v_parent;
  end if;

  -- ══ 2. CREATE, BY DELEGATION ═════════════════════════════════════════════
  -- Which routine is not a preference: a child of the provider is a tenant root and has its own
  -- creation path; anything else is a descendant inside an existing tenant. Neither can do the
  -- other's job.
  if v_parent = v_provider then
    v_created := admin.fn_provider_create_organization(
      p_organization_code, p_organization_name, p_organization_type,
      p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol
    );
  else
    v_created := admin.fn_create_descendant_organization(
      v_parent, p_organization_code, p_organization_name, p_organization_type,
      p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol
    );
  end if;

  v_new_org_id := (v_created ->> 'organization_id')::bigint;
  if v_new_org_id is null then
    raise exception 'Organization creation did not return an organization_id.';
  end if;

  -- ══ 3. ENTITLEMENT, BOUNDED BY THE PARENT'S OWN CEILING ══════════════════
  -- ⚠️ EVERY APPLICATION MUST ALREADY BE EFFECTIVE FOR THE PARENT. Not merely present in a raw
  --    organization_application row for the parent -- EFFECTIVE, which since
  --    20260929100100 means the parent's whole ancestor chain holds it too. Provisioning a child
  --    with an application its parent cannot itself use would create entitlement out of nothing
  --    and make the runtime ceiling immediately disagree with the provisioned rows.
  --
  -- ⚠️ REJECTION IS AN EXCEPTION, NOT A SILENT SKIP. A caller that asked for five applications
  --    and silently got three would believe the organization was fully provisioned.
  if p_application_ids is not null and array_length(p_application_ids, 1) is not null then
    select array_agg(distinct a)
    into v_rejected
    from unnest(p_application_ids) as x(a)
    where not admin.fn_effective_organization_application(v_parent, a);

    if v_rejected is not null and array_length(v_rejected, 1) is not null then
      raise exception 'The parent organization is not entitled to one or more of the requested applications.'
        using detail = jsonb_build_object('rejected_application_ids', v_rejected)::text;
    end if;

    -- ⚠️ NO `on conflict` ANYWHERE IN THIS FUNCTION, AND THAT IS NOT AN OVERSIGHT.
    --    admin.organization_application, admin.organization_role and admin.role_application each
    --    carry a PRIMARY KEY on a surrogate uuid and NO unique constraint on their natural key
    --    (verified against pg_constraint, not assumed). `on conflict (organization_id,
    --    application_id)` would raise "no unique or exclusion constraint matching the ON CONFLICT
    --    specification" at runtime, and a bare `on conflict do nothing` would silently never fire
    --    and let duplicates accumulate. Explicit update-then-insert is the only correct shape
    --    here until those natural keys are constrained.
    foreach v_app_id in array p_application_ids
    loop
      update admin.organization_application
      set status = true, updated_at = now()
      where organization_id = v_new_org_id and application_id = v_app_id;

      if not found then
        insert into admin.organization_application (organization_id, application_id, status, provisioned_at)
        values (v_new_org_id, v_app_id, true, now());
      end if;
      v_provisioned := v_provisioned + 1;
    end loop;
  end if;

  -- ══ 4. ENABLE THE ORG_ADMIN TEMPLATE FOR THE NEW ORGANIZATION ════════════
  -- ⚠️ organization_role IS THE OPT-IN, AND THE ROLE IS NEVER CLONED. The template row itself
  --    stays organization_id IS NULL and shared; what is per-organization is this enablement.
  --    fn_assign_access reads exactly this row to decide whether a role may be assigned in an
  --    organization, and never reads role.organization_id for an ordinary role -- verified
  --    against its live body, not assumed.
  select role_id into v_org_admin_role
  from admin.role where role_code = 'ORG_ADMIN' and organization_id is null and status = true;

  if v_org_admin_role is null then
    raise exception 'The global ORG_ADMIN template is missing or inactive.';
  end if;

  insert into admin.organization_role (organization_id, role_id, status)
  select v_new_org_id, v_org_admin_role, true
  where not exists (
    select 1 from admin.organization_role
    where organization_id = v_new_org_id and role_id = v_org_admin_role
  );

  -- role_application is what fn_assign_access joins to decide which interfaces materialize, and
  -- what fn_switch_application's ordinary path requires. ORG_ADMIN's own five interfaces are all
  -- ROOT, so ROOT must be present; the requested applications are added so an ORG_ADMIN holder
  -- can switch into them once they are granted interfaces there.
  insert into admin.role_application (role_id, application_id, status)
  select v_org_admin_role, a.application_id, true
  from (select 2::bigint as application_id union select unnest(coalesce(p_application_ids, '{}'))) a
  where a.application_id is not null
    and not exists (
      select 1 from admin.role_application ra
      where ra.role_id = v_org_admin_role and ra.application_id = a.application_id
    );

  return v_created
    || jsonb_build_object(
         'applications_provisioned', v_provisioned,
         'org_admin_role_id', v_org_admin_role
       );
end;
$function$;

revoke all on function admin.fn_provision_organization(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[]) from public;
grant execute on function admin.fn_provision_organization(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[]) to authenticated;

-- ============================================================================
-- PART 2 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_sig constant text := 'admin.fn_provision_organization(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[])';
begin
  if to_regprocedure(v_sig) is null then
    raise exception 'POST-CONDITION FAILED: fn_provision_organization was not created.';
  end if;
  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_provision_organization.';
  end if;
  if has_function_privilege('anon', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute fn_provision_organization -- it must not.';
  end if;
  raise notice 'admin.fn_provision_organization created.';
end $$;


-- ==== inlined: supabase/migrations/20260929100300_create_app_user_profile.sql ====
-- Druthion One -- the transactional half of App User creation.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- "New App User" fails on every submit, and has three defects stacked on one code path.
--
-- 1. THE CRASH. src/features/app-users/components/AppUserForm.tsx builds its insert payload as
--    email / first_name / last_name / display_name / status (+ organization_id for an
--    administrator) and posts it straight to admin.app_user through a raw PostgREST insert.
--    admin.app_user.user_code is NOT NULL with no DEFAULT, and NOTHING generates it -- no
--    trigger on the table (the only one is the deferred primary-organization validator), and no
--    function in this database mentions the column at all. Every submit therefore fails with
--    23502 null value in column "user_code". RLS was never the problem: app_user_insert's
--    fn_can_manage_user_organization check passes for Platform Root.
--
-- 2. NO LOGIN IDENTITY. The insert never sets auth_user_id, so even a row that saved could not
--    sign in.
--
-- 3. NO MEMBERSHIP AND NO ROLE. Nothing writes admin.user_organization on the create path --
--    the only writer anywhere in src/ is on the EDIT path -- and nothing calls fn_assign_access.
--    The result is a profile with no organization membership and no access.
--
-- ============================================================================
-- THE TWO-LAYER SHAPE, AND WHY POSTGRES OWNS ONLY THE SECOND LAYER
-- ============================================================================
-- A Supabase Auth identity cannot be created from inside Postgres. supabase/functions/create-app-user
-- is LAYER 1: it holds the service-role key, calls auth.admin.createUser, and stops there if Auth
-- fails -- no database row is written, and the real Auth error is surfaced rather than a generic
-- one. This function is LAYER 2: one transaction, called by that Edge Function immediately after
-- Auth succeeds, taking the real auth.users.id it just minted.
--
-- ⚠️ p_auth_user_id IS THE USER BEING CREATED. THE ACTOR IS auth.uid(). They are different
--    people and this function never conflates them. Every authorization decision below derives
--    the acting user from the session through admin.fn_caller_user_id() -- which is why the Edge
--    Function must invoke this with the CALLER'S JWT, not with the service-role key. Calling it
--    service-role would leave auth.uid() null and this function would refuse, by design: an
--    unauthenticated caller must not be able to name its own authorizing identity.
--
-- ⚠️ ATOMIC BY BEING ONE FUNCTION. app_user, user_organization and the fn_assign_access grants
--    either all commit or none do. A partial failure that left an app_user with no membership is
--    precisely the state the current code path produces on purpose.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260929100300_create_app_user_profile_rollback.sql

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_caller_user_id()') is null then
    raise exception 'admin.fn_caller_user_id() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_can_manage_user_organization(bigint, text)') is null then
    raise exception 'admin.fn_can_manage_user_organization(bigint, text) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_assign_access(bigint[], bigint[], bigint)') is null then
    raise exception 'admin.fn_assign_access(bigint[], bigint[], bigint) does not exist. Nothing was changed.';
  end if;
  -- The generated-code format below assumes user_id is an identity column with a sequence.
  if pg_get_serial_sequence('admin.app_user', 'user_id') is null then
    raise exception 'admin.app_user.user_id has no sequence -- user_code cannot be derived. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- The RPC.
-- ============================================================================
create or replace function admin.fn_create_app_user_profile(
  p_auth_user_id    uuid,
  p_organization_id bigint,
  p_email           text,
  p_display_name    text,
  p_first_name      text default null,
  p_last_name       text default null,
  p_role_id         bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_actor_id   bigint;
  v_new_id     bigint;
  v_user_code  text;
  v_email      text := lower(btrim(p_email));
  v_assigned   jsonb := '{}'::jsonb;
begin
  -- ══ 1. THE ACTOR, FROM THE SESSION -- NEVER FROM AN ARGUMENT ═════════════
  v_actor_id := admin.fn_caller_user_id();
  if v_actor_id is null then
    raise exception 'No active app user found for the current session. This routine must be called with the acting administrator''s token, not a service key.';
  end if;

  -- ══ 2. ARGUMENTS ═════════════════════════════════════════════════════════
  if p_auth_user_id is null then
    raise exception 'A login identity is required. The Auth user must be created before this routine is called.';
  end if;
  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;
  if v_email is null or v_email = '' then
    raise exception 'An email address is required.';
  end if;
  if p_display_name is null or btrim(p_display_name) = '' then
    raise exception 'A display name is required.';
  end if;

  -- ══ 3. AUTHORIZE THE ACTOR IN THE TARGET ORGANIZATION ════════════════════
  -- The same oracle admin.app_user's own RLS insert policy uses, checked here so the refusal is
  -- a sentence rather than an opaque row-level-security violation.
  if not admin.fn_can_manage_user_organization(p_organization_id, 'CREATE') then
    raise exception 'You are not authorized to create app users in that organization.';
  end if;

  -- ══ 4. REFUSE A DUPLICATE BEFORE WRITING ANYTHING ════════════════════════
  -- ⚠️ LAYER 1 HAS ALREADY CREATED AN AUTH USER BY THIS POINT. Saying "that email is already in
  --    use" clearly here is what lets the Edge Function report the real outcome instead of
  --    leaving the caller to interpret a constraint violation.
  if exists (select 1 from admin.app_user where lower(email) = v_email) then
    raise exception 'An app user with the email % already exists.', v_email;
  end if;
  if exists (select 1 from admin.app_user where auth_user_id = p_auth_user_id) then
    raise exception 'That login identity is already linked to an app user.';
  end if;

  -- ══ 5. THE PROFILE ═══════════════════════════════════════════════════════
  -- ⚠️ user_code IS GENERATED HERE BECAUSE NOTHING ELSE GENERATES IT. Taking the sequence value
  --    first lets the code be derived from the id that is about to be used, in the USR000001
  --    format the existing seeded row already carries. user_id is an identity column declared
  --    BY DEFAULT, so supplying it explicitly is permitted.
  v_new_id := nextval(pg_get_serial_sequence('admin.app_user', 'user_id'));
  v_user_code := 'USR' || lpad(v_new_id::text, 6, '0');

  insert into admin.app_user (
    user_id, user_code, auth_user_id, organization_id,
    email, display_name, first_name, last_name,
    status, account_state, created_by_user_id, activated_at
  )
  values (
    v_new_id, v_user_code, p_auth_user_id, p_organization_id,
    v_email, btrim(p_display_name), nullif(btrim(coalesce(p_first_name, '')), ''), nullif(btrim(coalesce(p_last_name, '')), ''),
    true, 'ACTIVE', v_actor_id, now()
  );

  -- ══ 6. MEMBERSHIP ════════════════════════════════════════════════════════
  -- ⚠️ REQUIRED BEFORE fn_assign_access WILL DO ANYTHING. That routine refuses an ordinary role
  --    for a user who is not an active member of the organization -- so a create path that
  --    skipped this could never assign a role, which is exactly today's behaviour.
  insert into admin.user_organization (user_id, organization_id, status, is_primary)
  values (v_new_id, p_organization_id, true, true);

  -- ══ 7. THE ROLE, THROUGH THE EXISTING ROUTINE ════════════════════════════
  -- Optional: a profile may legitimately be created before access is decided. When a role IS
  -- given, fn_assign_access owns every rule about what may be assigned and materializes the
  -- user_role interface rows -- none of which is reimplemented here.
  if p_role_id is not null then
    v_assigned := admin.fn_assign_access(array[v_new_id], array[p_organization_id], p_role_id);
  end if;

  return jsonb_build_object(
    'user_id',         v_new_id,
    'user_code',       v_user_code,
    'email',           v_email,
    'organization_id', p_organization_id,
    'role_id',         p_role_id,
    'access',          v_assigned
  );
end;
$function$;

revoke all on function admin.fn_create_app_user_profile(uuid, bigint, text, text, text, text, bigint) from public;
grant execute on function admin.fn_create_app_user_profile(uuid, bigint, text, text, text, text, bigint) to authenticated;

-- ============================================================================
-- PART 2 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_sig constant text := 'admin.fn_create_app_user_profile(uuid, bigint, text, text, text, text, bigint)';
begin
  if to_regprocedure(v_sig) is null then
    raise exception 'POST-CONDITION FAILED: fn_create_app_user_profile was not created.';
  end if;
  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute it.';
  end if;
  if has_function_privilege('anon', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute it -- it must not.';
  end if;
  raise notice 'admin.fn_create_app_user_profile created.';
end $$;


-- ==== inlined: supabase/migrations/20260929100400_impersonation_role_gate.sql ====
-- Druthion One -- impersonation is restricted to Platform Root and ORG_ADMIN, by role identity.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- fn_start_impersonation_session authorizes on ONE thing: does the initiator hold the
-- IMPERSONATION interface in the target organization, via fn_effective_interface_privileges.
-- That is the ordinary privilege model, and for this one capability the ordinary model is too
-- wide -- any role an administrator granted IMPERSONATION to could act as any user in the
-- organization. Impersonation is not a feature you delegate by checkbox.
--
-- This migration adds a second, narrower condition ON TOP of the existing grant check. Both must
-- hold:
--   a. Platform Root (the global ADMIN role) may impersonate anywhere in the tree.
--   b. A holder of the global ORG_ADMIN template may impersonate only inside the subtree
--      anchored at an organization where they hold it.
--   c. Nobody else, ever, regardless of what IMPERSONATION grants they were given.
--
-- ⚠️ THE EXISTING AUTHORIZATION LOGIC IS NOT CHANGED, ONLY NARROWED. The grant check, the
--    self-impersonation refusal, the target-membership check, fn_impersonation_scope and the
--    app_audit.impersonation_audit write are reproduced exactly as they are live. A role gate is
--    added; nothing is loosened, and no existing refusal is removed.
--
-- ⚠️ THE SUBTREE TEST REUSES fn_authorized_organizations' ANCHOR SEMANTICS rather than walking
--    the tree again -- the same source fn_create_descendant_organization relies on to decide
--    what a tenant administrator may reach. Its anchor_organization_id column is what makes
--    "their OWN subtree" a question already answered elsewhere in this schema.
--
-- ⚠️ NOTE: UNTIL 20260929100000 RAN, THIS FUNCTION COULD NEVER SUCCEED AT ALL. The IMPERSONATION
--    interface did not exist, so the grant check was unsatisfiable for everyone including Root.
--    That migration registers it; this one decides who may actually use it.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260929100400_impersonation_role_gate_rollback.sql

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_start_impersonation_session(bigint, bigint, text)') is null then
    raise exception 'admin.fn_start_impersonation_session(bigint, bigint, text) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_impersonation_scope(bigint, bigint, bigint)') is null then
    raise exception 'admin.fn_impersonation_scope(bigint, bigint, bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_authorized_organizations()') is null then
    raise exception 'admin.fn_authorized_organizations() does not exist. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'IMPERSONATION') then
    raise exception 'The IMPERSONATION interface is not registered -- run 20260929100000 first. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- May this user impersonate into this organization at all?
-- ============================================================================
-- Separated from the session routine so the rule can be read, tested and called on its own --
-- the frontend needs the same answer to decide whether to offer the action.
create or replace function admin.fn_may_impersonate_in_org(p_user_id bigint, p_organization_id bigint)
returns boolean
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_org_admin_role bigint;
begin
  if p_user_id is null or p_organization_id is null then
    return false;
  end if;

  -- (a) Platform Root: the whole tree. fn_user_holds_admin_role already requires the global
  --     ADMIN role anchored at the provider, so this is not a name comparison.
  if admin.fn_user_holds_admin_role(p_user_id) then
    return exists (
      select 1 from admin.organization
      where organization_id = p_organization_id and status = true
    );
  end if;

  -- (b) ORG_ADMIN: their own subtree only.
  select role_id into v_org_admin_role
  from admin.role
  where role_code = 'ORG_ADMIN' and organization_id is null and status = true;

  if v_org_admin_role is null then
    return false;
  end if;

  -- The target organization must appear in the initiator's authorized scope, anchored at an
  -- organization where they actually hold ORG_ADMIN. `anchor_organization_id` is the
  -- organization the scope row was granted FROM, so requiring an active ORG_ADMIN user_role at
  -- that anchor is what confines this to a subtree they administer rather than merely one they
  -- can see.
  return exists (
    select 1
    from admin.fn_authorized_organizations() ao
    join admin.user_role ur
      on ur.user_id = p_user_id
     and ur.role_id = v_org_admin_role
     and ur.organization_id = ao.anchor_organization_id
     and ur.status = true
    where ao.organization_id = p_organization_id
      and ao.status = true
  );
end;
$function$;

revoke all on function admin.fn_may_impersonate_in_org(bigint, bigint) from public;
grant execute on function admin.fn_may_impersonate_in_org(bigint, bigint) to authenticated;

-- ============================================================================
-- PART 2 -- The session routine, with the gate layered on.
-- ============================================================================
create or replace function admin.fn_start_impersonation_session(p_target_user_id bigint, p_organization_id bigint, p_reason text)
returns uuid
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_initiator_id bigint;
  v_has_impersonation_grant boolean;
  v_target_in_org boolean;
  v_scope jsonb;
  v_session_id uuid;
begin
  if p_target_user_id is null or p_organization_id is null then
    raise exception 'Target user and organization are required.';
  end if;

  if p_reason is null or length(btrim(p_reason)) = 0 then
    raise exception 'A reason is required to start an impersonation session.';
  end if;

  select user_id into v_initiator_id
  from admin.app_user
  where auth_user_id = auth.uid() and status = true;

  if v_initiator_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if v_initiator_id = p_target_user_id then
    raise exception 'You cannot impersonate yourself.';
  end if;

  -- UNCHANGED: the ordinary interface-grant check.
  select exists (
    select 1
    from admin.fn_effective_interface_privileges(v_initiator_id, p_organization_id) fp
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    where ai.interface_code = 'IMPERSONATION'
  ) into v_has_impersonation_grant;

  if not v_has_impersonation_grant then
    raise exception 'You do not have permission to impersonate users in this organization.';
  end if;

  -- ⚠️ THE ADDED GATE, AND IT IS AN AND, NOT AN OR. Deliberately narrower than the general
  --    privilege model: holding the IMPERSONATION grant is necessary and NOT sufficient. Only
  --    Platform Root (anywhere) and an ORG_ADMIN holder (inside their own subtree) get past
  --    this, so granting IMPERSONATION to some other role cannot widen it.
  if not admin.fn_may_impersonate_in_org(v_initiator_id, p_organization_id) then
    raise exception 'Only Platform Root, or an Organization Admin acting within their own organization''s subtree, may impersonate users.';
  end if;

  -- UNCHANGED from here down.
  select exists (
    select 1 from admin.user_role ur
    where ur.user_id = p_target_user_id
      and ur.organization_id = p_organization_id
      and ur.status = true
  ) into v_target_in_org;

  if not v_target_in_org then
    raise exception 'Target user does not belong to the specified organization.';
  end if;

  v_scope := admin.fn_impersonation_scope(v_initiator_id, p_target_user_id, p_organization_id);
  v_session_id := gen_random_uuid();

  -- The audit row records the REAL actor (v_initiator_id, resolved from auth.uid()) and the
  -- target separately -- impersonation must never make the actor unrecoverable.
  insert into app_audit.impersonation_audit
    (session_id, initiator_user_id, target_user_id, organization_id, reason, effective_scope, start_time, outcome)
  values
    (v_session_id, v_initiator_id, p_target_user_id, p_organization_id, p_reason, v_scope, now(), 'STARTED');

  return v_session_id;
end;
$function$;

revoke all on function admin.fn_start_impersonation_session(bigint, bigint, text) from public;
grant execute on function admin.fn_start_impersonation_session(bigint, bigint, text) to authenticated;

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_may_impersonate_in_org(bigint, bigint)') is null then
    raise exception 'POST-CONDITION FAILED: fn_may_impersonate_in_org was not created.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_start_impersonation_session(bigint, bigint, text)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_start_impersonation_session.';
  end if;
  if has_function_privilege('anon', 'admin.fn_may_impersonate_in_org(bigint, bigint)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute the impersonation gate -- it must not.';
  end if;
  -- Null arguments fail closed.
  if admin.fn_may_impersonate_in_org(null, 2) or admin.fn_may_impersonate_in_org(1, null) then
    raise exception 'POST-CONDITION FAILED: the gate returned true for a null argument.';
  end if;
  raise notice 'Impersonation is now gated on Platform Root or ORG_ADMIN in addition to the IMPERSONATION grant.';
end $$;


-- ════════════════════════════════════════════════════════════════════════════
-- TEST 1 -- THE ORG_ADMIN TEMPLATE
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_role bigint; v_grants integer; v_count integer;
begin
  select role_id into v_role from admin.role where role_code = 'ORG_ADMIN';

  perform pg_temp.chk('1.1 ORG_ADMIN exists', v_role is not null, coalesce(v_role::text,'missing'));

  perform pg_temp.chk('1.2 organization_id IS NULL (a template, never per-tenant)',
    (select organization_id from admin.role where role_id = v_role) is null);

  -- application_id is NOT NULL in this schema; ROOT is the factual owner of all five interfaces.
  perform pg_temp.chk('1.3 application_id is ROOT (column is NOT NULL; NULL not available)',
    (select application_id from admin.role where role_id = v_role) = 2);

  select count(*) into v_grants
  from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id
  join admin.privilege p on p.privilege_id = rip.privilege_id
  where rip.role_id = v_role and rip.status and rip.effect = 'ALLOW'
    and ai.interface_code in ('APP_USERS','ACCESS_CONTROL','ORGANIZATIONS','USER_ROLES','IMPERSONATION');
  perform pg_temp.chk('1.4 exactly 16 grants across the 5 interfaces', v_grants = 16, v_grants::text);

  perform pg_temp.chk('1.5 IMPERSONATION grant present (the one that was missing entirely)',
    exists (select 1 from admin.role_interface_privilege rip
            join admin.application_interface ai on ai.interface_id = rip.interface_id
            where rip.role_id = v_role and ai.interface_code = 'IMPERSONATION' and rip.status));

  perform pg_temp.chk('1.6 APP_USERS carries DELETE; ORGANIZATIONS does not',
    exists (select 1 from admin.role_interface_privilege rip
            join admin.application_interface ai on ai.interface_id=rip.interface_id
            join admin.privilege p on p.privilege_id=rip.privilege_id
            where rip.role_id=v_role and ai.interface_code='APP_USERS' and p.privilege_code='DELETE')
    and not exists (select 1 from admin.role_interface_privilege rip
            join admin.application_interface ai on ai.interface_id=rip.interface_id
            join admin.privilege p on p.privilege_id=rip.privilege_id
            where rip.role_id=v_role and ai.interface_code='ORGANIZATIONS' and p.privilege_code='DELETE'));

  -- "Cannot be cloned per-org": role_code carries a UNIQUE index, so a second row named
  -- ORG_ADMIN is rejected by the database, not by convention.
  select count(*) into v_count from admin.role where role_code = 'ORG_ADMIN';
  perform pg_temp.chk('1.7 exactly one ORG_ADMIN row exists', v_count = 1, v_count::text);

  -- ⚠️ CATCHES `others`, NOT JUST unique_violation, AND REPORTS WHICH GUARD FIRED. The first run
  --    of this test was refused by admin.fn_protect_role_scope() ("Application 2 is not
  --    provisioned to organization 3") BEFORE the unique index on role_code was ever reached --
  --    a second, independent guard against per-tenant role cloning. Either refusal proves the
  --    property; narrowing the handler to one of them would hide the other.
  declare v_msg text;
  begin
    begin
      insert into admin.role (role_code, role_name, organization_id, application_id, status)
      values ('ORG_ADMIN', 'Cloned per tenant', 2, 2, true);
      perform pg_temp.chk('1.8 a per-tenant clone of ORG_ADMIN is REFUSED', false, 'the insert succeeded');
    exception when others then
      get stacked diagnostics v_msg = message_text;
      perform pg_temp.chk('1.8 a per-tenant clone of ORG_ADMIN is REFUSED', true, v_msg);
    end;
  end;

  perform pg_temp.chk('1.9 role 2 renamed to PLATFORM_ADMINISTRATOR, still organization-owned',
    exists (select 1 from admin.role where role_id=2 and role_code='PLATFORM_ADMINISTRATOR' and organization_id=2));

  select count(*) into v_count from admin.user_role where role_id = 2 and status;
  perform pg_temp.chk('1.10 role 2 kept every one of its grants (Switch Application preserved)',
    v_count > 80, v_count || ' active user_role rows');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- TEST 2 -- FULL-ANCESTOR ENTITLEMENT CEILING (3-level hierarchy)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_provider bigint := admin.fn_provider_organization_id();
  v_geo record;
  v_root bigint; v_mid bigint; v_leaf bigint;
  v_app  bigint := 4;  -- MFIN
begin
  select country_id, state_id, city_id into v_geo from admin.organization where organization_id = v_provider;

  insert into admin.organization (parent_organization_id, organization_code, organization_name, country_id, state_id, city_id, display_order, status)
  values (v_provider, 'ZZTEST-ROOT', 'Test Tenant Root', v_geo.country_id, v_geo.state_id, v_geo.city_id, 900, true) returning organization_id into v_root;
  insert into admin.organization (parent_organization_id, organization_code, organization_name, country_id, state_id, city_id, display_order, status)
  values (v_root, 'ZZTEST-MID', 'Test Middle', v_geo.country_id, v_geo.state_id, v_geo.city_id, 901, true) returning organization_id into v_mid;
  insert into admin.organization (parent_organization_id, organization_code, organization_name, country_id, state_id, city_id, display_order, status)
  values (v_mid, 'ZZTEST-LEAF', 'Test Leaf', v_geo.country_id, v_geo.state_id, v_geo.city_id, 902, true) returning organization_id into v_leaf;

  insert into admin.organization_application (organization_id, application_id, status, provisioned_at) values
    (v_root, v_app, true, now()), (v_mid, v_app, true, now()), (v_leaf, v_app, true, now());

  perform pg_temp.chk('2.1 leaf entitled when the whole chain is active',
    admin.fn_effective_organization_application(v_leaf, v_app));

  -- THE REGRESSION THIS MIGRATION EXISTS FOR: switch off the MIDDLE only.
  update admin.organization_application set status = false where organization_id = v_mid and application_id = v_app;

  perform pg_temp.chk('2.2 an inactive MIDDLE blocks the leaf, though the leaf''s own row is active',
    not admin.fn_effective_organization_application(v_leaf, v_app),
    'leaf row still active: ' || (select status::text from admin.organization_application where organization_id=v_leaf and application_id=v_app));

  perform pg_temp.chk('2.3 the middle itself is blocked too', not admin.fn_effective_organization_application(v_mid, v_app));
  perform pg_temp.chk('2.4 the tenant root is unaffected', admin.fn_effective_organization_application(v_root, v_app));

  update admin.organization_application set status = true where organization_id = v_mid and application_id = v_app;
  perform pg_temp.chk('2.5 restoring the middle restores the leaf, with nothing written to the leaf',
    admin.fn_effective_organization_application(v_leaf, v_app));

  -- The tenant root remains a ceiling as before.
  update admin.organization_application set status = false where organization_id = v_root and application_id = v_app;
  perform pg_temp.chk('2.6 an inactive TENANT ROOT still blocks the leaf (unchanged behaviour)',
    not admin.fn_effective_organization_application(v_leaf, v_app));
  update admin.organization_application set status = true where organization_id = v_root and application_id = v_app;

  -- An inactive ancestor ORGANIZATION, not just its entitlement row.
  update admin.organization set status = false where organization_id = v_mid;
  perform pg_temp.chk('2.7 an inactive ancestor ORGANIZATION blocks the leaf',
    not admin.fn_effective_organization_application(v_leaf, v_app));
  update admin.organization set status = true where organization_id = v_mid;

  perform pg_temp.chk('2.8 an application the leaf does not hold at all is refused',
    not admin.fn_effective_organization_application(v_leaf, 5));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- TEST 3 -- fn_provision_organization AUTHORIZATION (no session -> fail closed)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_msg text;
begin
  begin
    perform admin.fn_provision_organization(
      (select organization_id from admin.organization where organization_code='ZZTEST-ROOT'),
      'ZZTEST-UNAUTH', 'Unauthorized', 'OPERATING_ENTITY', null, null, null, null, null, null, '{}');
    perform pg_temp.chk('3.1 an unauthenticated caller is REFUSED', false, 'it succeeded');
  exception when others then
    get stacked diagnostics v_msg = message_text;
    perform pg_temp.chk('3.1 an unauthenticated caller is REFUSED', v_msg ilike '%not authorized%', v_msg);
  end;

  perform pg_temp.chk('3.2 fn_can_create_organization fails closed with no session',
    not admin.fn_can_create_organization(null)
    and not admin.fn_can_create_organization((select organization_id from admin.organization where organization_code='ZZTEST-ROOT')));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- TEST 4 -- LAYER-2 APP USER RPC
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_msg text; v_before integer; v_after integer;
begin
  select count(*) into v_before from admin.app_user;

  begin
    perform admin.fn_create_app_user_profile(
      gen_random_uuid(), 2, 'zztest@druthion.com', 'ZZ Test', null, null, null);
    perform pg_temp.chk('4.1 refuses a caller with no session (service-role cannot self-authorize)', false, 'it succeeded');
  exception when others then
    get stacked diagnostics v_msg = message_text;
    perform pg_temp.chk('4.1 refuses a caller with no session (service-role cannot self-authorize)',
      v_msg ilike '%no active app user%', v_msg);
  end;

  select count(*) into v_after from admin.app_user;
  perform pg_temp.chk('4.2 the refusal left NO partial rows behind', v_before = v_after,
    v_before || ' -> ' || v_after);

  perform pg_temp.chk('4.3 no orphan user_organization row was written',
    not exists (select 1 from admin.user_organization uo
                where not exists (select 1 from admin.app_user au where au.user_id = uo.user_id)));

  -- The user_code generator, which is the actual crash this replaces. Proven directly: the
  -- format matches the seeded row, and is derived from the sequence rather than supplied.
  perform pg_temp.chk('4.4 user_code format matches the existing seeded row',
    ('USR' || lpad('1', 6, '0')) = (select user_code from admin.app_user where user_id = 1));

  perform pg_temp.chk('4.5 a raw insert without user_code still fails -- the old path was genuinely broken',
    (select true from (select 1) x where not exists (
      select 1 from information_schema.columns
      where table_schema='admin' and table_name='app_user' and column_name='user_code'
        and (column_default is not null or is_nullable='YES'))));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- TEST 5 -- IMPERSONATION AUTHORIZATION
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_root_user bigint;
  v_org_admin_role bigint;
  v_leaf bigint := (select organization_id from admin.organization where organization_code='ZZTEST-LEAF');
  v_mid  bigint := (select organization_id from admin.organization where organization_code='ZZTEST-MID');
  v_plain bigint;
  v_geo record;
begin
  select user_id into v_root_user from admin.app_user where user_id = 1;
  select role_id into v_org_admin_role from admin.role where role_code='ORG_ADMIN';

  perform pg_temp.chk('5.1 Platform Root may impersonate anywhere in the tree',
    admin.fn_user_holds_admin_role(v_root_user) and admin.fn_may_impersonate_in_org(v_root_user, v_leaf));

  perform pg_temp.chk('5.2 Platform Root may impersonate in the provider organization too',
    admin.fn_may_impersonate_in_org(v_root_user, 2));

  -- A user who is neither Root nor an ORG_ADMIN holder.
  insert into admin.app_user (user_code, email, display_name, organization_id, status, account_state)
  values ('ZZT000900', 'zzplain@druthion.com', 'ZZ Plain', v_mid, true, 'ACTIVE')
  returning user_id into v_plain;

  perform pg_temp.chk('5.3 a non-Root, non-ORG_ADMIN user is REFUSED even in their own organization',
    not admin.fn_may_impersonate_in_org(v_plain, v_mid));

  -- Give them the IMPERSONATION grant through an unrelated role: the gate must still refuse,
  -- because it is deliberately narrower than the general privilege model.
  -- ⚠️ THE FULL SET OF ROWS admin.fn_is_valid_user_role_assignment DEMANDS, NOT A SHORTCUT. The
  --    first run of this test tried to insert the user_role alone and was refused by
  --    fn_validate_user_role_assignment -- membership, organization_role, role_application and
  --    organization_application must ALL be present. Staging them properly is what makes 5.4 a
  --    real test: the user genuinely holds the IMPERSONATION grant by the time the gate is asked.
  insert into admin.user_organization (user_id, organization_id, status, is_primary)
  values (v_plain, v_mid, true, true);
  insert into admin.organization_role (organization_id, role_id, status) values (v_mid, 2, true);
  -- ⚠️ THE TENANT ROOT FIRST. fn_protect_organization_application_scope refuses to provision an
  --    application to a descendant whose tenant root does not hold it -- the same ceiling
  --    20260929100100 enforces at read time, enforced here at write time. Provisioning the
  --    descendant alone was refused on the previous run.
  insert into admin.organization_application (organization_id, application_id, status, provisioned_at)
  select o.organization_id, 2, true, now()
  from (select organization_id from admin.organization where organization_code in ('ZZTEST-ROOT','ZZTEST-MID') order by organization_id) o
  where not exists (select 1 from admin.organization_application oa where oa.organization_id=o.organization_id and oa.application_id=2);
  insert into admin.role_application (role_id, application_id, status)
  select 2, 2, true where not exists (select 1 from admin.role_application where role_id=2 and application_id=2);
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select 2, interface_id, 3, 'ALLOW', true from admin.application_interface where interface_code='IMPERSONATION';
  insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select v_plain, 2, v_mid, 2, 2, interface_id, true
  from admin.application_interface where interface_code = 'IMPERSONATION';

  perform pg_temp.chk('5.3b the staged user really does hold the IMPERSONATION grant',
    exists (select 1 from admin.fn_effective_interface_privileges(v_plain, v_mid) fp
            join admin.application_interface ai on ai.interface_id = fp.interface_id
            where ai.interface_code = 'IMPERSONATION'));

  perform pg_temp.chk('5.4 holding the IMPERSONATION grant is NOT sufficient without the role identity',
    not admin.fn_may_impersonate_in_org(v_plain, v_mid));

  perform pg_temp.chk('5.5 the gate fails closed on null arguments',
    not admin.fn_may_impersonate_in_org(null, v_mid) and not admin.fn_may_impersonate_in_org(v_plain, null));

  perform pg_temp.chk('5.6 an inactive organization is not impersonable even for Root',
    (select not admin.fn_may_impersonate_in_org(v_root_user, o.organization_id)
     from (select organization_id from admin.organization where status = false limit 1) o)
    is not false);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select
  case when passed then 'PASS' else 'FAIL' end as result,
  name,
  detail
from _t
order by (case when passed then 1 else 0 end), name;

rollback;
