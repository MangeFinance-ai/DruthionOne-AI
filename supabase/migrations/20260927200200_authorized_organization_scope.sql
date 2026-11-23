-- Druthion One -- M-B: authorized organization scope.
--
-- ============================================================================
-- WHAT THIS ANSWERS, AND WHAT IT DELIBERATELY DOES NOT
-- ============================================================================
-- One question, for the signed-in caller:
--
--     "Which organizations may I see and manage at the ORGANIZATION CONTROL PLANE?"
--
-- ⚠️ THAT IS NOT "WHICH ORGANIZATIONS' BUSINESS DATA MAY I READ", AND CONFLATING THE TWO
--    WOULD BE A TENANT-ISOLATION BUG. Control-plane scope is the Organization Hub
--    question: which nodes of the hierarchy may this caller list, navigate and
--    administer. Business-data access stays with admin.fn_can_access_organization(),
--    which this migration does not touch and which no consumer may skip because a row
--    appeared here. A row from this function means "you may see this organization exists
--    and administer it as a node", never "you may read its invoices".
--
-- ============================================================================
-- THE NON-CIRCULAR INVARIANT -- THE WHOLE REASON THIS SLICE EXISTS
-- ============================================================================
-- D2-00c established that the obvious implementation is a trap. Making the privilege
-- oracle hierarchy-aware closes a loop:
--
--     fn_authorized_organizations -> fn_has_interface_privilege_in_org
--        -> hierarchy-aware privilege lookup -> fn_authorized_organizations -> ...
--
-- unbounded mutual recursion, inside functions that RLS policies invoke per row.
--
-- ⚠️ THE INVARIANT: THE PRIVILEGE ORACLE IS NEVER CALLED WITH AN ORGANIZATION THE CALLER
--    DOES NOT ALREADY HAVE A ROW IN. Descendants are admitted by STRUCTURE -- they are
--    descendants of a proven anchor -- never by re-testing privilege on each one.
--
--    Two strictly one-directional layers. Layer 2 may call layer 1; layer 1 must never
--    call layer 2:
--
--      Layer 1  admin.fn_effective_interface_privileges / fn_has_interface_privilege_in_org
--               Exact-match, hierarchy-blind. UNCHANGED by this migration.
--      Layer 2  admin.fn_authorized_organizations   <- created here, calls layer 1
--
--    Concretely: fn_has_interface_privilege_in_org is evaluated ONLY over `candidates`,
--    which is derived from the caller's own user_organization and user_role rows. It is
--    never evaluated inside the recursive walk.
--
-- ============================================================================
-- PRECEDENCE -- ONE ROW PER ORGANIZATION, DETERMINISTIC
-- ============================================================================
--     PROVIDER  >  ADMIN_ANCHOR  >  SUBTREE  >  MEMBERSHIP
--
-- Ties within SUBTREE (an organization reachable from two anchors) resolve by smallest
-- depth, then smallest anchor_organization_id, then organization_id. Fully ordered, so
-- the row is the same on every call.
--
-- ============================================================================
-- WHAT THIS MIGRATION DOES NOT TOUCH
-- ============================================================================
-- Additive only. No policy, no existing function, no table, no trigger, no D1 object.
-- Asserted, not promised: PART 0 hashes the twelve named authority functions, every RLS
-- policy in the database, the D1 object surface and the M-A provider objects, and PART 5
-- proves each is byte-identical.
--
--   * no rewiring of the six DRUTHION_PLATFORM string-match occurrences. M-A's resolver
--     exists and is used HERE ONLY AS A CONSISTENCY ASSERTION (PART 1.10) -- never in the
--     function body. Redefining confirmed-administrator semantics inside M-B would be a
--     silent authorization change wearing a scope-function costume. That rewiring is its
--     own reviewed slice.
--   * no hierarchy cycle-PREVENTION. This function is cycle-SAFE (it terminates on
--     corrupt data); making cycles impossible is a write-path trigger change, deferred.
--   * no caller validation on fn_effective_interface_privileges (M-C).
--   * nothing in production consumes this function yet. M-B establishes and proves the
--     primitive; consumers come later.
--
-- Reversible: supabase/rollbacks/20260927200200_authorized_organization_scope_rollback.sql
-- Verified by: supabase/probes/authorized_organization_scope_verify.sql

begin;

-- ============================================================================
-- PART 0 -- Baselines. Captured before anything is created.
-- ============================================================================

-- 0.1 the authority functions that must come out byte-identical, oid-keyed.
create temporary table _mb_pre_definitions on commit drop as
select p.oid                            as fn_oid,
       p.oid::regprocedure::text        as signature,
       md5(pg_get_functiondef(p.oid))   as definition_hash
from pg_proc p
where p.oid = any (array[
  to_regprocedure('admin.fn_user_holds_admin_role(bigint)'),
  to_regprocedure('admin.fn_is_confirmed_administrator()'),
  to_regprocedure('admin.fn_is_confirmed_administrator_in_org(bigint)'),
  to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)'),
  to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)'),
  to_regprocedure('admin.fn_platform_root_organization_picker()'),
  to_regprocedure('admin.fn_can_access_organization(bigint)'),
  to_regprocedure('admin.fn_can_create_organization(bigint)'),
  to_regprocedure('admin.fn_can_update_organization(bigint,bigint)'),
  to_regprocedure('admin.fn_can_delete_organization(bigint)'),
  to_regprocedure('admin.fn_caller_user_id()'),
  to_regprocedure('admin.fn_provider_organization_id()')
]::oid[]);

-- 0.2 the complete RLS policy surface, and the object counts that prove nothing
--     structural was created.
--
-- ⚠️ EVERY POLICY IN EVERY SCHEMA, NOT JUST admin. A scope function has no business
--    changing a policy anywhere, and hashing the lot costs one row.
create temporary table _mb_pre_surface on commit drop as
select
  (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
     from pg_policies p)                                                as policy_hash,
  (select count(*) from pg_policies)                                    as policy_count,
  -- ⚠️ TEMP SCHEMAS ARE EXCLUDED, AND THIS MIGRATION'S OWN TEMP TABLES ARE WHY.
  --    The first draft counted every schema but pg_catalog/information_schema/pg_toast,
  --    so _mb_pre_definitions and _mb_pre_surface -- created by this very block -- landed
  --    in pg_temp_N and made the count change between baseline and assertion. PART 4
  --    then failed with "the number of tables/views changed", which was true and
  --    completely uninteresting. Measured, not predicted: it failed on the first run.
  (select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname not in ('pg_catalog','information_schema')
      and n.nspname !~ '^pg_te?mp'
      and n.nspname !~ '^pg_toast'
      and c.relkind in ('r','p','v','m'))                               as relation_count,
  (select count(*) from pg_trigger t where not t.tgisinternal)          as trigger_count,
  -- 0.3 the Developer 1 object surface: columns, ACLs and RLS state.
  (select md5(coalesce(string_agg(
            c.relname||'|'||c.relrowsecurity||'|'||coalesce(array_to_string(c.relacl,','),'-')||'|'||
            (select coalesce(string_agg(a.attname||':'||a.atttypid::regtype::text, ',' order by a.attnum), '')
               from pg_attribute a where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped),
            E'\n' order by c.relname), ''))
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'admin'
      and c.relname in ('app_user','user_creation_request','user_organization',
                        'user_context','user_role'))                    as d1_surface_hash,
  -- 0.4 M-A provider identity.
  (select count(*) from admin.platform_provider)                        as provider_rows,
  (select pp.organization_id from admin.platform_provider pp)           as provider_org_id;

-- ============================================================================
-- PART 1 -- Preflight. Every precondition asked of the live catalog.
--
-- ⚠️ NOTHING HERE IS INFERRED FROM A MIGRATION FILE. On this project the repository and
--    the Supabase ledger do not line up: `version` is an execution timestamp, `name` the
--    source identity, and two migrations known to be live exist in no repository file at
--    all. The catalog is the only authority.
-- ============================================================================
do $preflight$
declare
  v_col        text;
  v_missing    text;
  v_iface      int;
  v_priv       int;
  v_provider   bigint;
  v_string_id  bigint;
begin
  -- 1.1 schema and client roles ---------------------------------------------
  if to_regnamespace('admin') is null then
    raise exception 'Schema "admin" does not exist. Nothing was changed.';
  end if;
  foreach v_missing in array array['anon','authenticated','service_role'] loop
    if not exists (select 1 from pg_roles where rolname = v_missing) then
      raise exception 'Role "%" does not exist; this is not a Supabase database. Nothing was changed.', v_missing;
    end if;
  end loop;

  -- 1.2 the tables this function reads, and the exact columns it depends on --
  for v_col, v_missing in
    select * from (values
      ('organization',      'organization_id'),
      ('organization',      'parent_organization_id'),
      ('organization',      'organization_code'),
      ('organization',      'organization_name'),
      ('organization',      'status'),
      ('user_organization', 'user_id'),
      ('user_organization', 'organization_id'),
      ('user_organization', 'status'),
      ('user_role',         'user_id'),
      ('user_role',         'organization_id'),
      ('user_role',         'status')
    ) t(rel, col)
  loop
    if to_regclass('admin.' || v_col) is null then
      raise exception 'admin.% does not exist. Nothing was changed.', v_col;
    end if;
    if not exists (select 1 from information_schema.columns
                   where table_schema = 'admin' and table_name = v_col and column_name = v_missing) then
      raise exception 'admin.%.% does not exist. Nothing was changed.', v_col, v_missing;
    end if;
  end loop;

  -- ⚠️ THE RETURNED TYPES ARE TAKEN FROM THE LIVE COLUMNS, NOT GUESSED. The signature
  --    below declares organization_code and organization_name as `character varying`,
  --    matching admin.fn_platform_root_organization_picker(), which is the existing
  --    repository convention for projecting these same two columns. If the live columns
  --    are ever something else, this refuses rather than silently casting.
  if not exists (select 1 from information_schema.columns
                 where table_schema='admin' and table_name='organization'
                   and column_name='organization_code' and data_type='character varying') then
    raise exception 'admin.organization.organization_code is not character varying. The return signature of fn_authorized_organizations would not match the live column. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns
                 where table_schema='admin' and table_name='organization'
                   and column_name='organization_name' and data_type='character varying') then
    raise exception 'admin.organization.organization_name is not character varying. Nothing was changed.';
  end if;

  -- 1.3 the caller helper and the privilege oracle ---------------------------
  if to_regprocedure('admin.fn_caller_user_id()') is null then
    raise exception 'admin.fn_caller_user_id() does not exist; caller identity cannot be derived. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception 'admin.fn_has_interface_privilege_in_org(bigint,text[],text) does not exist; there is no privilege oracle to anchor on. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'admin.fn_is_confirmed_administrator() does not exist; the provider arm has no predicate. Nothing was changed.';
  end if;

  -- 1.4 every baselined function must be present -----------------------------
  if (select count(*) from _mb_pre_definitions) <> 12 then
    raise exception 'Expected to baseline 12 existing functions, found %. One is absent or has an unexpected signature; this migration asserts they are unchanged and cannot do so. Nothing was changed.',
      (select count(*) from _mb_pre_definitions);
  end if;

  -- 1.5 the new signature must not already exist, under any kind -------------
  if to_regprocedure('admin.fn_authorized_organizations()') is not null then
    raise exception 'admin.fn_authorized_organizations() already exists. This migration will not adopt an object it did not create. Nothing was changed.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'admin' and p.proname = 'fn_authorized_organizations') then
    raise exception 'A routine named admin.fn_authorized_organizations already exists (possibly a different overload). Nothing was changed.';
  end if;
  if to_regclass('admin.fn_authorized_organizations') is not null then
    raise exception 'A relation named admin.fn_authorized_organizations exists. Nothing was changed.';
  end if;

  -- 1.6 the ORGANIZATIONS interface must exist and be active -----------------
  -- ⚠️ MATCHED BY CODE, NOT BY ID, BECAUSE THAT IS WHAT THE ORACLE DOES.
  --    fn_has_interface_privilege_in_org filters `ai.interface_code = any(p_interface_codes)`
  --    across every application. More than one active ORGANIZATIONS interface is therefore
  --    not an error -- the oracle would accept any of them -- but zero is fatal: the
  --    anchor test could never return true and every tenant caller would silently get an
  --    empty result.
  select count(*) into v_iface
  from admin.application_interface ai
  where ai.interface_code = 'ORGANIZATIONS' and ai.status = true;
  if v_iface = 0 then
    raise exception 'No ACTIVE application_interface with interface_code = ORGANIZATIONS exists. The anchor test could never succeed and this function would return nothing for every tenant caller. Nothing was changed.';
  end if;

  -- 1.7 the READ privilege must exist and be active --------------------------
  select count(*) into v_priv
  from admin.privilege pr
  where pr.privilege_code = 'READ' and pr.status = true;
  if v_priv <> 1 then
    raise exception 'Expected exactly one active privilege with privilege_code = READ, found %. Nothing was changed.', v_priv;
  end if;

  -- 1.8 no RLS policy anywhere may already mention the new function ----------
  if exists (select 1 from pg_policies
             where coalesce(qual,'') ~* '\yfn_authorized_organizations\y'
                or coalesce(with_check,'') ~* '\yfn_authorized_organizations\y') then
    raise exception 'A policy already references fn_authorized_organizations. Nothing was changed.';
  end if;

  -- 1.9 the schema default function ACL, inspected ON PURPOSE ----------------
  -- ⚠️ THIS IS THE M-A LESSON, ENCODED AS A PREFLIGHT. Schema-level default privileges
  --    grant service_role EXECUTE on every function created in schema admin, at CREATE
  --    time, with no GRANT statement anywhere. M-A's post-conditions checked anon,
  --    authenticated and PUBLIC, passed, and were wrong. PART 4 revokes service_role
  --    explicitly and PART 5 asserts the absence. This notice makes the inherited grant
  --    visible in the migration's own output so it is never a surprise again.
  raise notice 'Schema admin default FUNCTION privileges in force: %',
    coalesce((select string_agg(a.grantee::regrole::text || '=' || a.privilege_type, ', ' order by a.grantee::regrole::text)
                from pg_default_acl d
                join pg_namespace n on n.oid = d.defaclnamespace
                cross join lateral aclexplode(d.defaclacl) a
               where n.nspname = 'admin' and d.defaclobjtype = 'f'),
             '(none -- no inherited grants expected)');

  -- 1.10 M-A provider identity exists and agrees with the string match -------
  -- ⚠️ A CONSISTENCY ASSERTION ONLY. The resolver is NOT used in the function body and
  --    NOT used to define confirmed-administrator semantics. It is checked here so that
  --    if provider identity has drifted since M-A, this migration stops rather than
  --    building scope semantics on top of an inconsistency.
  if to_regclass('admin.platform_provider') is null
     or to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'M-A provider identity objects are missing. Nothing was changed.';
  end if;
  select admin.fn_provider_organization_id() into v_provider;
  select o.organization_id into v_string_id
  from admin.organization o
  where o.organization_code = 'DRUTHION_PLATFORM'
    and o.parent_organization_id is null
    and o.status = true;
  if v_provider is null then
    raise exception 'fn_provider_organization_id() returned NULL -- no provider is designated. Nothing was changed.';
  end if;
  if v_provider is distinct from v_string_id then
    raise exception 'Provider identity disagreement: resolver says %, the DRUTHION_PLATFORM string match says %. M-B does not rewire either, but it will not be built on top of a disagreement. Nothing was changed.',
      v_provider, coalesce(v_string_id::text, 'nothing');
  end if;

  raise notice 'Preflight passed. Provider = organization_id % (resolver and string match agree). Active ORGANIZATIONS interfaces: %.', v_provider, v_iface;
end $preflight$;

-- ============================================================================
-- PART 2 -- admin.fn_authorized_organizations()
--
-- ⚠️ NO user_id PARAMETER, AND THAT IS A SECURITY PROPERTY, NOT AN ERGONOMIC ONE.
--    D2's standing rule: a browser-supplied user_id must never itself establish
--    authority. This function derives the caller from admin.fn_caller_user_id(), which
--    reads auth.uid(). There is no argument to forge.
--
-- ⚠️ EVERY COLUMN REFERENCE IN THE BODY IS TABLE-QUALIFIED. The RETURNS TABLE column
--    names are in scope inside the body as output parameters; an unqualified
--    `organization_id` is ambiguous between the parameter and the column and fails to
--    plan. admin.fn_platform_root_organization_picker() qualifies for the same reason.
--
-- ⚠️ FAILS CLOSED FOR AN UNAUTHENTICATED CALLER. fn_caller_user_id() returns NULL,
--    every candidate arm matches nothing, and fn_is_confirmed_administrator() resolves
--    to false -- so the result is zero rows, not every row.
-- ============================================================================
create function admin.fn_authorized_organizations()
returns table (
  organization_id        bigint,
  parent_organization_id bigint,
  organization_code      character varying,
  organization_name      character varying,
  status                 boolean,
  depth                  integer,
  scope_source           text,
  anchor_organization_id bigint
)
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  with recursive

  caller as (
    select admin.fn_caller_user_id() as user_id
  ),

  -- ── ARM 1 -- PROVIDER ──────────────────────────────────────────────────────
  -- A confirmed Platform Root administrator inspects the COMPLETE hierarchy, including
  -- inactive organizations, because Organization Hub must be able to see and reactivate
  -- a deactivated branch.
  --
  -- ⚠️ CONFIRMED-ADMINISTRATOR SEMANTICS ARE WHATEVER THE LIVE CHAIN SAYS. This calls
  --    admin.fn_is_confirmed_administrator() and does not restate its rules. In
  --    particular it is NOT "member of the provider organization": that function requires
  --    an ADMIN role with role.organization_id IS NULL, held IN the provider
  --    organization. Plain staff membership grants nothing here.
  --
  -- ⚠️ THIS ARM IS CONTROL-PLANE VISIBILITY ONLY. It does not widen
  --    fn_can_access_organization and confers no business-data access.
  provider_scope as (
    select o.organization_id             as organization_id,
           o.parent_organization_id      as parent_organization_id,
           o.organization_code           as organization_code,
           o.organization_name           as organization_name,
           o.status                      as status,
           0                             as depth,
           'PROVIDER'::text              as scope_source,
           null::bigint                  as anchor_organization_id
    from admin.organization o
    where coalesce(admin.fn_is_confirmed_administrator(), false)
  ),

  -- ── ANCHOR CANDIDATES ──────────────────────────────────────────────────────
  -- ⚠️ ONLY ORGANIZATIONS THE CALLER ALREADY HAS AN EXPLICIT, ACTIVE ROW IN. This set
  --    bounds every call to the privilege oracle, and that bound is what keeps the design
  --    acyclic. It is deliberately small: the caller's own memberships and role
  --    assignments, deduplicated (admin.user_organization carries no uniqueness on
  --    (user_id, organization_id), so duplicates are real and must be collapsed).
  candidates as (
    select distinct uo.organization_id as organization_id
    from admin.user_organization uo
    join caller c on c.user_id = uo.user_id
    where uo.status = true
      and uo.organization_id is not null
    union
    select distinct ur.organization_id
    from admin.user_role ur
    join caller c on c.user_id = ur.user_id
    where ur.status = true
      and ur.organization_id is not null
  ),

  -- The candidate must be a real, ACTIVE organization.
  -- ⚠️ ACTIVE IS REQUIRED ON THE TENANT SIDE, MATCHING fn_can_access_organization, which
  --    begins `o.status = true`. A deactivated organization is not administrable by its
  --    own members; only the provider arm sees it.
  candidate_orgs as (
    select o.organization_id as organization_id
    from candidates cd
    join admin.organization o on o.organization_id = cd.organization_id
    where o.status = true
  ),

  -- ── ANCHOR TEST -- the ONLY place the privilege oracle is called ──────────
  -- Exactly one evaluation per candidate. Never inside the walk below.
  anchors as (
    select co.organization_id as organization_id
    from candidate_orgs co
    where admin.fn_has_interface_privilege_in_org(
            co.organization_id, array['ORGANIZATIONS'], 'READ')
  ),

  -- ── ARMS 2 and 3 -- ADMIN_ANCHOR + SUBTREE, by structural descent ─────────
  -- ⚠️ CYCLE SAFETY IS PATH-BASED, NOT DEPTH-BASED. The live write path has no cycle
  --    protection (trg_protect_organization_hierarchy blocks only self-parenting), so a
  --    multi-node cycle A->B->C->A can already exist in this data. A `depth < n` ceiling
  --    alone would still walk the cycle n times and emit duplicate, wrong rows before
  --    stopping. Carrying the visited path and refusing to re-enter a node makes the walk
  --    terminate at the cycle's edge with correct rows. The depth ceiling is kept as a
  --    SECONDARY bound only.
  --
  -- ⚠️ AN INACTIVE NODE BLOCKS THE BRANCH -- it is not merely skipped. `child.status`
  --    is filtered in the RECURSIVE step, so an inactive B is never emitted AND never
  --    expanded, which is what stops an active C beneath it from being reached. Testing
  --    only the final descendant's status would have admitted C.
  walk as (
    select a.organization_id                 as organization_id,
           a.organization_id                 as anchor_organization_id,
           0                                 as depth,
           array[a.organization_id]          as visited
    from anchors a
    union all
    select child.organization_id,
           w.anchor_organization_id,
           w.depth + 1,
           array_append(w.visited, child.organization_id)
    from walk w
    join admin.organization child
      on child.parent_organization_id = w.organization_id
    where child.status = true
      and not (child.organization_id = any (w.visited))
      and w.depth < 32
  ),

  anchored_scope as (
    select o.organization_id        as organization_id,
           o.parent_organization_id as parent_organization_id,
           o.organization_code      as organization_code,
           o.organization_name      as organization_name,
           o.status                 as status,
           w.depth                  as depth,
           case when w.depth = 0 then 'ADMIN_ANCHOR'::text else 'SUBTREE'::text end as scope_source,
           w.anchor_organization_id as anchor_organization_id
    from walk w
    join admin.organization o on o.organization_id = w.organization_id
  ),

  -- ── ARM 4 -- MEMBERSHIP ───────────────────────────────────────────────────
  -- ⚠️ MEMBERSHIP MEANS admin.user_organization, NOT admin.user_role. A role assignment
  --    naming an organization makes that organization an anchor CANDIDATE, but it does
  --    not by itself authorize seeing the organization: the standing D2 rule is that
  --    user_role alone is not membership authorization. If the caller holds
  --    ORGANIZATIONS/READ there they get ADMIN_ANCHOR from the arm above; otherwise a
  --    bare role row yields nothing.
  --
  -- ⚠️ MEMBERSHIP NEVER PROPAGATES. Self only. anchor_organization_id is NULL because
  --    membership anchors nothing -- that NULL is the machine-readable statement that no
  --    subtree follows from this row.
  membership_scope as (
    select o.organization_id        as organization_id,
           o.parent_organization_id as parent_organization_id,
           o.organization_code      as organization_code,
           o.organization_name      as organization_name,
           o.status                 as status,
           0                        as depth,
           'MEMBERSHIP'::text       as scope_source,
           null::bigint             as anchor_organization_id
    from admin.user_organization uo
    join caller c on c.user_id = uo.user_id
    join admin.organization o on o.organization_id = uo.organization_id
    where uo.status = true
      and o.status = true
  ),

  combined as (
    select * from provider_scope
    union all
    select * from anchored_scope
    union all
    select * from membership_scope
  ),

  -- ── DEDUPLICATION -- exactly one row per organization, deterministically ──
  -- PROVIDER > ADMIN_ANCHOR > SUBTREE > MEMBERSHIP, then smallest depth, then smallest
  -- anchor, then organization_id. Total order, so the chosen row never varies between
  -- calls or plans.
  ranked as (
    select cb.*,
           row_number() over (
             partition by cb.organization_id
             order by case cb.scope_source
                        when 'PROVIDER'     then 1
                        when 'ADMIN_ANCHOR' then 2
                        when 'SUBTREE'      then 3
                        when 'MEMBERSHIP'   then 4
                        else 5
                      end,
                      cb.depth,
                      cb.anchor_organization_id nulls first,
                      cb.organization_id
           ) as rn
    from combined cb
  )

  select r.organization_id,
         r.parent_organization_id,
         r.organization_code,
         r.organization_name,
         r.status,
         r.depth,
         r.scope_source,
         r.anchor_organization_id
  from ranked r
  where r.rn = 1
  order by r.organization_id;
$function$;

comment on function admin.fn_authorized_organizations() is
  'Organization CONTROL-PLANE scope for the signed-in caller: which organizations they may see and administer as hierarchy nodes. NOT business-data access -- consumers must still call admin.fn_can_access_organization() for data. Caller derived from auth.uid() via admin.fn_caller_user_id(); no user_id argument, so nothing can be forged from a request body. One row per organization, precedence PROVIDER > ADMIN_ANCHOR > SUBTREE > MEMBERSHIP. Anchors are tested with fn_has_interface_privilege_in_org ONLY over organizations the caller already has a row in; descendants are admitted structurally, never by re-testing privilege -- that is the invariant keeping the design acyclic. Inactive organizations block subtree propagation; the provider arm alone sees inactive nodes. Cycle-safe via a visited-path array, with depth < 32 as a secondary bound.';

-- ============================================================================
-- PART 3 -- Grants.
--
-- ⚠️ authenticated GETS EXECUTE ON PURPOSE. Unlike M-A's resolver, this function is a
--    client-facing scope projection: Organization Hub calls it to render the tree the
--    signed-in user may administer. It is safe to expose precisely because it takes no
--    argument and derives the caller from auth.uid().
--
-- ⚠️ service_role IS REVOKED EXPLICITLY, AND THIS LINE IS THE ENTIRE M-A LESSON.
--    The schema default privileges grant service_role EXECUTE on every function created
--    in schema admin, at CREATE time, with no GRANT anywhere. M-A did not revoke it, its
--    post-conditions did not check it, and live verification found service_role holding
--    EXECUTE it was never meant to have. No Edge Function needs a per-caller scope
--    projection -- service_role has no auth.uid(), so this function would return zero
--    rows for it anyway -- so the grant would be surface with no caller.
-- ============================================================================
revoke all on function admin.fn_authorized_organizations() from public;
revoke all on function admin.fn_authorized_organizations() from anon;
revoke all on function admin.fn_authorized_organizations() from service_role;

grant execute on function admin.fn_authorized_organizations() to authenticated;

-- ============================================================================
-- PART 4 -- Closing assertions.
-- ============================================================================
do $postcondition$
declare
  v_pre      record;
  v_changed  text;
  v_present  int;
  v_oid      oid := to_regprocedure('admin.fn_authorized_organizations()');
begin
  -- 4.1 the function exists exactly once -------------------------------------
  if v_oid is null then
    raise exception 'POST-CONDITION FAILED: admin.fn_authorized_organizations() does not exist.';
  end if;
  if (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'admin' and p.proname = 'fn_authorized_organizations') <> 1 then
    raise exception 'POST-CONDITION FAILED: more than one routine named fn_authorized_organizations exists.';
  end if;

  -- 4.2 security posture ------------------------------------------------------
  if not exists (select 1 from pg_proc p
                 where p.oid = v_oid
                   and p.prosecdef                                   -- SECURITY DEFINER
                   and p.provolatile = 's'                           -- STABLE
                   and p.proretset                                   -- returns a set
                   and p.proconfig is not null
                   and exists (select 1 from unnest(p.proconfig) cfg where cfg like 'search\_path=%')) then
    raise exception 'POST-CONDITION FAILED: fn_authorized_organizations is not a STABLE, SECURITY DEFINER, set-returning function with a pinned search_path.';
  end if;

  -- ⚠️ THE OWNER MATTERS FOR A SECURITY DEFINER FUNCTION. It executes as this role, so a
  --    surprise owner would mean it runs with unexpected authority.
  if (select p.proowner::regrole::text from pg_proc p where p.oid = v_oid)
     is distinct from (select n.nspowner::regrole::text from pg_namespace n where n.nspname = 'admin') then
    raise exception 'POST-CONDITION FAILED: fn_authorized_organizations is owned by %, which is not the owner of schema admin (%). A SECURITY DEFINER function executes as its owner.',
      (select p.proowner::regrole::text from pg_proc p where p.oid = v_oid),
      (select n.nspowner::regrole::text from pg_namespace n where n.nspname = 'admin');
  end if;

  -- 4.3 the intended grant, and only the intended grant ----------------------
  if not has_function_privilege('authenticated', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot EXECUTE fn_authorized_organizations. Organization Hub is the intended caller.';
  end if;
  if has_function_privilege('anon', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can EXECUTE fn_authorized_organizations.';
  end if;
  if has_function_privilege('public', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: PUBLIC can EXECUTE fn_authorized_organizations.';
  end if;
  if has_function_privilege('service_role', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: service_role can EXECUTE fn_authorized_organizations. The schema default privileges grant this at CREATE time; PART 3 revokes it. This is exactly the defect M-A shipped.';
  end if;

  -- 4.4 nothing structural was created ---------------------------------------
  select * into v_pre from _mb_pre_surface;

  if (select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace
       where n.nspname not in ('pg_catalog','information_schema')
         and n.nspname !~ '^pg_te?mp'
         and n.nspname !~ '^pg_toast'
         and c.relkind in ('r','p','v','m')) <> v_pre.relation_count then
    raise exception 'POST-CONDITION FAILED: the number of tables/views changed. This migration creates a function and nothing else.';
  end if;
  if (select count(*) from pg_trigger t where not t.tgisinternal) <> v_pre.trigger_count then
    raise exception 'POST-CONDITION FAILED: the number of triggers changed. This migration creates no trigger.';
  end if;
  if (select count(*) from pg_policies) <> v_pre.policy_count then
    raise exception 'POST-CONDITION FAILED: the number of RLS policies changed. This migration creates no policy.';
  end if;

  -- 4.5 no RLS policy anywhere was altered -----------------------------------
  if (select md5(coalesce(string_agg(
                p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
                array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
                E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
        from pg_policies p) <> v_pre.policy_hash then
    raise exception 'POST-CONDITION FAILED: an RLS policy definition changed. M-B must be additive.';
  end if;

  -- 4.6 no baselined authority function changed -------------------------------
  select count(*) into v_present
  from _mb_pre_definitions h join pg_proc p on p.oid = h.fn_oid;
  if v_present <> 12 then
    raise exception 'POST-CONDITION FAILED: % of 12 baselined functions still exist by oid. One was dropped or recreated.', v_present;
  end if;

  select string_agg(h.signature, ', ') into v_changed
  from _mb_pre_definitions h
  join pg_proc p on p.oid = h.fn_oid
  where md5(pg_get_functiondef(p.oid)) <> h.definition_hash;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: these existing function definitions differ: %', v_changed;
  end if;

  -- 4.7 no Developer 1 object changed -----------------------------------------
  if (select md5(coalesce(string_agg(
                c.relname||'|'||c.relrowsecurity||'|'||coalesce(array_to_string(c.relacl,','),'-')||'|'||
                (select coalesce(string_agg(a.attname||':'||a.atttypid::regtype::text, ',' order by a.attnum), '')
                   from pg_attribute a where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped),
                E'\n' order by c.relname), ''))
        from pg_class c join pg_namespace n on n.oid = c.relnamespace
       where n.nspname = 'admin'
         and c.relname in ('app_user','user_creation_request','user_organization',
                           'user_context','user_role')) <> v_pre.d1_surface_hash then
    raise exception 'POST-CONDITION FAILED: a Developer 1 object (columns, ACL or RLS state) changed. M-B reads them and must alter nothing.';
  end if;

  -- 4.8 M-A provider identity is untouched -------------------------------------
  if (select count(*) from admin.platform_provider) <> v_pre.provider_rows
     or (select pp.organization_id from admin.platform_provider pp) is distinct from v_pre.provider_org_id then
    raise exception 'POST-CONDITION FAILED: the provider identity row changed.';
  end if;
  if has_table_privilege('service_role', 'admin.platform_provider', 'SELECT')
     or has_function_privilege('service_role', 'admin.fn_provider_organization_id()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: the M-A ACL correction has been undone -- service_role holds access to the provider identity objects again.';
  end if;

  -- 4.9 nothing consumes the new function yet -----------------------------------
  -- ⚠️ M-B ESTABLISHES A PRIMITIVE AND NOTHING MORE. If a policy or routine already
  --    referenced it, this migration is not the change that is running.
  if exists (select 1 from pg_policies
             where coalesce(qual,'') ~* '\yfn_authorized_organizations\y'
                or coalesce(with_check,'') ~* '\yfn_authorized_organizations\y')
     or exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                where p.oid <> v_oid
                  and n.nspname not in ('pg_catalog','information_schema')
                  and p.prosrc ~* '\yfn_authorized_organizations\y') then
    raise exception 'POST-CONDITION FAILED: something already consumes fn_authorized_organizations. No production code should consume it in this migration.';
  end if;

  raise notice 'M-B complete. admin.fn_authorized_organizations() created: STABLE, SECURITY DEFINER, pinned search_path, EXECUTE to authenticated only.';
  raise notice '  Twelve existing functions verified byte-identical; policy surface, D1 objects and provider identity unchanged.';
  raise notice '  Nothing consumes it yet. The privilege oracle remains hierarchy-blind.';
end $postcondition$;

commit;

-- ============================================================================
-- PostgREST schema reload -- ISSUED, unlike M-A.
--
-- ⚠️ THE ASYMMETRY IS THE POINT. M-A's resolver is granted to no client role, so adding
--    it to the schema cache would only turn a meaningless 404 into a permission error
--    that confirms the object exists. This function IS meant to be called by
--    `authenticated` through PostgREST -- Organization Hub will invoke it as an RPC --
--    so without a reload every call returns PGRST202 "could not find the function in the
--    schema cache" until some later migration happens to reload it.
-- ============================================================================
notify pgrst, 'reload schema';
