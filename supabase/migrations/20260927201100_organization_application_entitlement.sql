-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260927201100  —  organization application entitlement  (M-H)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS CHANGES
--   Two new functions, one trigger, one unique index. Nothing existing is modified.
--     NEW  admin.fn_effective_organization_application(bigint,bigint)   → 24f5040133fb
--     NEW  admin.fn_protect_organization_application_scope()            → 15126c4ae940
--     NEW  trg_protect_organization_application_scope
--            BEFORE INSERT OR UPDATE ON admin.organization_application FOR EACH ROW
--     NEW  uq_organization_application_organization_application
--            UNIQUE (organization_id, application_id)
--   No row is written. No policy, ACL, default privilege, view or existing function
--   changes. No D1-owned object is touched.
--
-- THE MODEL
--   provider  (admin.fn_provider_organization_id(), never organization_code)
--     └── tenant root   — holds the tenant's entitlement CEILING
--           └── descendants at any depth — bounded by that one ceiling
--
-- ⚠️ THE CEILING IS THE TENANT ROOT, NOT THE PARENT. There is no walk up the chain
--    and no arbitrary ancestor inheritance: a three-deep descendant is bounded by
--    exactly the row a one-deep sibling is bounded by. An intermediate organization
--    is never a second, invisible ceiling. One consequence worth knowing: a
--    descendant under an INACTIVE intermediate organization is still entitled, as
--    long as its own organization and row are active and the tenant root holds the
--    application. Deactivating a middle organization does not disinherit its subtree.
--
-- RAW PROVISIONING vs EFFECTIVE ENTITLEMENT — THE POINT OF THE WHOLE SLICE
--   A row in admin.organization_application is a RAW fact: this was provisioned.
--   admin.fn_effective_organization_application answers a different question: may
--   this organization use this application RIGHT NOW. The two are deliberately not
--   kept in sync.
--
-- ⚠️ REVOCATION CASCADES NOTHING, AND THAT IS THE DESIGN. Switching a tenant root's
--    row to status = false leaves every descendant row exactly where it is — the
--    provisioning history survives — and effective entitlement for that whole
--    subtree becomes false on the very next call. Restoring the root restores them
--    all. Measured, both directions.
--
-- ⚠️ SO A TENANT ROOT CAN ALWAYS BE REVOKED, EVEN WITH ACTIVE DESCENDANT ROWS. A
--    guard that re-validated every active row on every UPDATE would make revocation
--    impossible without first disabling every descendant — and would brick ordinary
--    housekeeping on rows that were legitimately grandfathered. See the transition
--    rule in PART 3.
--
-- ⚠️ THE TRIGGER IS STRUCTURAL AND NEVER LOOKS AT THE CALLER. Not one role
--    predicate appears in it, and none may be added.
--    admin.fn_complete_organization_onboarding is SECURITY DEFINER and provisions a
--    brand-new tenant's applications BEFORE that caller holds any role at all — the
--    role is created in the very next statement (D1-2, 20260927201000). An authority
--    check here would break self-service signup for every customer. Actor
--    authorization stays in the four RLS policies on the table, which are untouched.
--    Verified: signup completes end to end with this trigger installed.
--
-- WHY A TRIGGER RATHER THAN A POLICY
--   A trigger applies to every writer — RLS-exempt roles, SECURITY DEFINER routines
--   that bypass policies entirely, and Platform Root. The same reasoning as M-F.
--
-- LIVE PRECONDITIONS, CONFIRMED BEFORE AUTHORING AND RE-CHECKED AT APPLY TIME
--   0 duplicate (organization_id, application_id) pairs · 0 non-internal triggers on
--   the table · 2 active descendant rows, both inside their tenant ceiling · 0 active
--   rows on globally inactive applications. No data remediation is required, and
--   PART 1 refuses rather than assuming any of it is still true.
--
-- ⚠️ ONE CONDITION IN THE HELPER IS BEYOND THE WRITTEN SPECIFICATION: an INACTIVE
--    ORGANIZATION HAS NO EFFECTIVE ENTITLEMENT. M-F deliberately permits
--    deactivating an ordinary tenant organization, so without this a switched-off
--    customer would keep every application it held. It is marked in the body and can
--    be struck if the intended semantics really are the opposite.
--
-- NOT MODIFIED (asserted in PART 1 and PART 5)
--   fn_switch_application · fn_save_organization_application ·
--   fn_effective_interface_privileges · the four organization_application RLS
--   policies · admin.application · admin.role_application ·
--   admin.application_interface · fn_complete_organization_onboarding (D1) ·
--   fn_create_tenant_organization · fn_protect_organization_hierarchy ·
--   fn_tenant_root_organization_id · app_user · user_organization · user_role · Auth
--
-- ⚠️ KNOWN FAIL-OPEN LEFT IN PLACE ON PURPOSE — M-H1. admin.fn_switch_application
--    checks organization_application.status but NOT application.status, and does not
--    consult effective entitlement at all, so a descendant whose tenant root has been
--    revoked can still switch into the application. M-H closes the WRITE path; the
--    READ path is a separate slice against an exact-match primitive.
--
-- ROLLBACK  supabase/rollbacks/20260927201100_organization_application_entitlement_rollback.sql
-- VERIFIED BY  supabase/probes/organization_application_entitlement_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — BASELINE. Captured before anything is written so PART 5 can prove that
-- exactly two functions appeared and nothing else moved. TEMP, dropped at commit.
-- ═══════════════════════════════════════════════════════════════════════════════
create temp table _mh_pre on commit drop as
select p.oid::regprocedure::text                                       as signature,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL)')              as acl
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

create temp table _mh_pre_pol on commit drop as
select p.polname,
       coalesce(pg_get_expr(p.polqual, p.polrelid), '')      as using_expr,
       coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '') as check_expr
from pg_policy p where p.polrelid = 'admin.organization_application'::regclass;

create temp table _mh_pre_rows on commit drop as
select organization_id, application_id, status, is_default
from admin.organization_application;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — PREFLIGHT. Every check REFUSES with a descriptive exception. None
-- repairs, deduplicates, deletes or adapts. The live facts this slice was designed
-- against are re-proved here rather than trusted.
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_provider bigint;
  v_n        integer;
  v_bad      text;
begin
  -- ── P0. The table and every column this slice reads ───────────────────────
  if to_regclass('admin.organization_application') is null then
    raise exception 'PREFLIGHT P0 FAILED: admin.organization_application does not exist.';
  end if;
  select string_agg(c.col, ', ' order by c.col) into v_bad
  from (values ('organization_id'),('application_id'),('status')) c(col)
  where not exists (select 1 from information_schema.columns
                    where table_schema = 'admin' and table_name = 'organization_application'
                      and column_name = c.col);
  if v_bad is not null then
    raise exception 'PREFLIGHT P0 FAILED: admin.organization_application is missing column(s): %', v_bad;
  end if;
  if to_regclass('admin.application') is null or to_regclass('admin.organization') is null then
    raise exception 'PREFLIGHT P0 FAILED: admin.application or admin.organization does not exist.';
  end if;

  -- ── P1. The canonical hierarchy resolvers, at their reviewed definitions ──
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'PREFLIGHT P1 FAILED: admin.fn_provider_organization_id() does not exist. M-A must be applied first.';
  end if;
  if to_regprocedure('admin.fn_tenant_root_organization_id(bigint)') is null then
    raise exception 'PREFLIGHT P1 FAILED: admin.fn_tenant_root_organization_id(bigint) does not exist. M-F must be applied first.';
  end if;
  select string_agg(q.line, '; ') into v_bad from (
    select e.sig || ' is ' || coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT') as line
    from (values ('admin.fn_tenant_root_organization_id(bigint)',  'c18594894495'),
                 ('admin.fn_protect_organization_hierarchy()',     '7bf95f66229e'),
                 ('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)', '8f7848141f6e')) e(sig, h)
    where to_regprocedure(e.sig) is null
       or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) is distinct from e.h
    order by e.sig) q;
  if v_bad is not null then
    raise exception 'PREFLIGHT P1 FAILED: the hierarchy objects M-H reasons about are not the reviewed ones: %', v_bad;
  end if;

  execute 'select admin.fn_provider_organization_id()' into v_provider;
  if v_provider is null then
    raise exception 'PREFLIGHT P1 FAILED: the provider resolver returned NULL. There is no canonical hierarchy to bound entitlement against.';
  end if;
  select count(*) into v_n from admin.organization o
  where o.organization_id = v_provider and o.parent_organization_id is null and o.status = true;
  if v_n <> 1 then
    raise exception 'PREFLIGHT P1 FAILED: the provider (organization_id %) is not a single active root — found % row(s).', v_provider, v_n;
  end if;

  -- ── P2. Neither new object already exists, under any signature ────────────
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin'
    and p.proname in ('fn_effective_organization_application', 'fn_protect_organization_application_scope');
  if v_bad is not null then
    raise exception 'PREFLIGHT P2 FAILED: M-H object(s) already exist (%). Review before re-running.', v_bad;
  end if;
  if exists (select 1 from pg_trigger
             where tgrelid = 'admin.organization_application'::regclass
               and tgname = 'trg_protect_organization_application_scope') then
    raise exception 'PREFLIGHT P2 FAILED: trg_protect_organization_application_scope already exists.';
  end if;
  if to_regclass('admin.uq_organization_application_organization_application') is not null then
    raise exception 'PREFLIGHT P2 FAILED: uq_organization_application_organization_application already exists.';
  end if;

  -- ── P3. NO DUPLICATE PAIRS ────────────────────────────────────────────────
  -- ⚠️ THE UNIQUE INDEX IN PART 4 WOULD FAIL ANYWAY; THIS REFUSES FIRST, WITH THE
  --    OFFENDING PAIRS NAMED, SO NOBODY IS TEMPTED TO "FIX" IT BY DELETING ROWS.
  --    M-H never deduplicates, never deletes, never merges. If this fires, a human
  --    decides which row is real.
  select string_agg(d.organization_id || '/' || d.application_id || ' ×' || d.n, ', ' order by d.organization_id, d.application_id)
    into v_bad
  from (select organization_id, application_id, count(*) as n
        from admin.organization_application
        group by organization_id, application_id having count(*) > 1) d;
  if v_bad is not null then
    raise exception 'PREFLIGHT P3 FAILED: duplicate (organization_id, application_id) pairs exist: %. M-H does not deduplicate — resolve these deliberately first.', v_bad;
  end if;

  -- ── P4. NO ACTIVE DESCENDANT ROW OUTSIDE ITS TENANT CEILING ───────────────
  -- ⚠️ THE ONE THAT DECIDES WHETHER THIS SLICE CAN SHIP AS A PLAIN TRIGGER. Existing
  --    violations would be retroactively invalid: the rows would survive, but any
  --    later re-activation of them would start failing, which is a defect surfacing
  --    weeks later rather than at deploy. Live was measured at zero; this proves it
  --    again at apply time and names every offender if not.
  select string_agg(v.line, '; ' order by v.line) into v_bad from (
    select o.organization_id || ' (' || o.organization_code || ') app ' || oa.application_id
           || ' — tenant root ' || admin.fn_tenant_root_organization_id(o.organization_id)::text
           || ' holds ' || coalesce((select r.status::text from admin.organization_application r
                                     where r.organization_id = admin.fn_tenant_root_organization_id(o.organization_id)
                                       and r.application_id = oa.application_id
                                     order by r.status desc limit 1), 'NO ROW') as line
    from admin.organization o
    join admin.organization_application oa on oa.organization_id = o.organization_id and oa.status = true
    where o.organization_id <> v_provider
      and admin.fn_tenant_root_organization_id(o.organization_id) is not null
      and admin.fn_tenant_root_organization_id(o.organization_id) <> o.organization_id
      and not exists (select 1 from admin.organization_application r
                      where r.organization_id = admin.fn_tenant_root_organization_id(o.organization_id)
                        and r.application_id = oa.application_id and r.status = true)) v;
  if v_bad is not null then
    raise exception 'PREFLIGHT P4 FAILED: active descendant provisioning rows already lie outside their tenant ceiling: %. Remediate deliberately before enforcing.', v_bad;
  end if;

  -- ── P5. NO ACTIVE ROW ON A GLOBALLY INACTIVE APPLICATION ──────────────────
  select string_agg(oa.organization_id || '/' || oa.application_id, ', ' order by oa.organization_id, oa.application_id)
    into v_bad
  from admin.organization_application oa
  join admin.application a on a.application_id = oa.application_id
  where oa.status = true and a.status = false;
  if v_bad is not null then
    raise exception 'PREFLIGHT P5 FAILED: active provisioning rows point at globally inactive applications: %. The new guard would reject re-activating them; resolve first.', v_bad;
  end if;

  -- ── P6. Active rows on non-canonical organizations ────────────────────────
  select string_agg(o.organization_id || ' (' || o.organization_code || ')', ', ' order by o.organization_id) into v_bad
  from admin.organization o
  where o.organization_id <> v_provider
    and admin.fn_tenant_root_organization_id(o.organization_id) is null
    and exists (select 1 from admin.organization_application oa
                where oa.organization_id = o.organization_id and oa.status = true);
  if v_bad is not null then
    raise exception 'PREFLIGHT P6 FAILED: organizations outside the canonical hierarchy hold active provisioning rows: %. Attach them under the provider (M-G) before enforcing.', v_bad;
  end if;

  -- ── P7. The table currently carries no trigger of its own ─────────────────
  -- ⚠️ ORDERING MATTERS ONCE THERE IS MORE THAN ONE. Live was measured at zero; if
  --    another trigger has appeared since, its interaction with this one must be
  --    reviewed rather than assumed — the same lesson D1-2 cost.
  select count(*) into v_n from pg_trigger
  where tgrelid = 'admin.organization_application'::regclass and not tgisinternal;
  if v_n <> 0 then
    raise exception 'PREFLIGHT P7 FAILED: admin.organization_application already carries % non-internal trigger(s). M-H was designed against zero; review the firing order first.', v_n;
  end if;

  -- ── P8. The four RLS policies are present and untouched by this slice ─────
  select count(*) into v_n from pg_policy where polrelid = 'admin.organization_application'::regclass;
  if v_n <> 4 then
    raise exception 'PREFLIGHT P8 FAILED: expected 4 RLS policies on admin.organization_application, found %. Actor authorization is not what this slice assumed.', v_n;
  end if;
  if not (select relrowsecurity from pg_class where oid = 'admin.organization_application'::regclass) then
    raise exception 'PREFLIGHT P8 FAILED: RLS is not enabled on admin.organization_application.';
  end if;

  -- ── P9. The D1 onboarding writer is a reviewed body ───────────────────────
  -- Not pinned to one hash: D1 legitimately revises it. But an unreviewed body is a
  -- writer whose interaction with this trigger nobody has checked.
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])')), E'\r\n', E'\n'), E'\r', E'\n')), 12)
    into v_bad;
  if v_bad is null or v_bad not in ('18af20d6fd92', '223234b33db3', 'ddd7e8f5f322') then
    raise exception 'PREFLIGHT P9 FAILED: the D1 onboarding function is % , which is not a reviewed body. It writes this table; its interaction with the new trigger is unverified.', coalesce(v_bad, 'ABSENT');
  end if;

  -- ── P10. The M-D posture, before a new function exists ────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f' and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'PREFLIGHT P10 FAILED: % admin function(s) are already PUBLIC-executable.', v_n;
  end if;

  select count(*) into v_n from admin.organization_application;
  raise notice 'Preflight passed: provider organization_id = %, % provisioning row(s), 0 duplicates, 0 out-of-ceiling descendants, 0 inactive-application rows, 0 existing triggers, 4 RLS policies intact.', v_provider, v_n;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — THE EFFECTIVE-ENTITLEMENT HELPER.
--
-- ⚠️ CREATED, THEN IMMEDIATELY CLOSED. PostgreSQL grants EXECUTE to PUBLIC on every
--    new function and ALTER DEFAULT PRIVILEGES cannot subtract it. service_role is
--    revoked explicitly too: no server-side caller requires it today, and the
--    schema's default privileges would otherwise hand it over. No schema-wide or
--    default ACL is changed — only these two new functions are normalized.
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function admin.fn_effective_organization_application(
  p_organization_id bigint,
  p_application_id bigint
)
returns boolean
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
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
$function$;

revoke all on function admin.fn_effective_organization_application(bigint,bigint) from public;
revoke all on function admin.fn_effective_organization_application(bigint,bigint) from anon;
revoke all on function admin.fn_effective_organization_application(bigint,bigint) from authenticated;
revoke all on function admin.fn_effective_organization_application(bigint,bigint) from service_role;

comment on function admin.fn_effective_organization_application(bigint,bigint) is
  'Effective application entitlement, recomputed on every call and never stored: true only when the application is active platform-wide, the organization is active, its own organization_application row is active, and - for a descendant - its tenant root (admin.fn_tenant_root_organization_id) also holds an ACTIVE row for the same application. The provider and tenant roots answer to no ceiling. Fails closed on NULL input, a missing provider, and any organization outside the canonical hierarchy. Raw provisioning rows are deliberately NOT kept in sync with this: revoking a tenant root leaves descendant rows in place and makes them ineffective immediately. Internal: postgres only.';

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — THE STRUCTURAL WRITE GUARD.
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function admin.fn_protect_organization_application_scope()
returns trigger
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_provider        bigint;
  v_root            bigint;
  v_entering_active boolean;
  v_org_status      boolean;
begin
  -- ══ 0. WHAT THIS TRIGGER IS, AND WHAT IT IS NOT ══════════════════════════
  -- ⚠️ STRUCTURAL ONLY. IT NEVER LOOKS AT WHO THE CALLER IS. Not one call to
  --    fn_is_confirmed_administrator, fn_can_access_organization, auth.uid() or any
  --    role predicate appears below, and none may be added.
  --
  --    The reason is concrete: admin.fn_complete_organization_onboarding is SECURITY
  --    DEFINER and provisions the applications of a brand-new tenant BEFORE that
  --    caller holds any role at all (the role is created in the next statement —
  --    see D1-2, 20260927201000). An authority check here would reject the INSERT
  --    and break self-service signup for every customer on the day this lands.
  --
  --    Actor authorization stays exactly where it already is: the four RLS policies
  --    on admin.organization_application. This trigger adds the rule RLS cannot
  --    express — one that also applies to RLS-exempt roles and to SECURITY DEFINER
  --    routines that bypass policies entirely.

  -- ══ 1. EXISTENCE — CHECKED ON EVERY WRITE ════════════════════════════════
  -- Cheap, and it makes every message below able to name a real row.
  select o.status into v_org_status
  from admin.organization o where o.organization_id = new.organization_id;
  if not found then
    raise exception 'Organization % does not exist, so it cannot be provisioned an application.', new.organization_id;
  end if;

  if not exists (select 1 from admin.application a where a.application_id = new.application_id) then
    raise exception 'Application % does not exist, so it cannot be provisioned to organization %.', new.application_id, new.organization_id;
  end if;

  -- ══ 2. THE TRANSITION RULE ═══════════════════════════════════════════════
  -- ⚠️ THE STRUCTURAL RULES BELOW APPLY TO ROWS *ENTERING* THE ACTIVE STATE, NOT TO
  --    EVERY TOUCH OF AN ALREADY-ACTIVE ROW. Without this distinction the guard
  --    would brick ordinary housekeeping: fn_save_organization_application clears
  --    is_default on an organization's other active rows with a plain UPDATE, and
  --    that UPDATE would re-validate a row that was legitimately grandfathered —
  --    for example a descendant row left active after its tenant root was revoked,
  --    which M-H deliberately permits. Re-validating it would make the whole
  --    organization's licensing screen unusable.
  --
  --    A row is "entering active" when it is inserted active, switched from inactive
  --    to active, or re-pointed at a different organization or application while
  --    active. Those are exactly the moments new entitlement is claimed.
  --
  -- ⚠️ AND THIS IS WHAT KEEPS TENANT-ROOT REVOCATION POSSIBLE. Setting a tenant
  --    root's row to status = false is not entering active, so it is never checked
  --    against anything — a root may be revoked while active descendant rows still
  --    exist. Those descendants keep their raw rows and lose effective entitlement
  --    through admin.fn_effective_organization_application, which is the whole point
  --    of separating raw from effective.
  v_entering_active :=
    new.status is true
    and (tg_op = 'INSERT'
         or old.status is distinct from true
         or new.application_id  is distinct from old.application_id
         or new.organization_id is distinct from old.organization_id);

  if not v_entering_active then
    -- An inactive row is historical configuration and is always allowed to exist,
    -- be edited, or be created after the fact. It grants nothing.
    return new;
  end if;

  -- ══ 3. THE ORGANIZATION MUST BE ACTIVE ═══════════════════════════════════
  if v_org_status is distinct from true then
    raise exception 'Organization % is inactive, so application % cannot be actively provisioned to it. Record it with status = false instead.', new.organization_id, new.application_id;
  end if;

  -- ══ 4. THE GLOBAL APPLICATION MUST BE ACTIVE ═════════════════════════════
  -- ⚠️ CLOSES A LIVE FAIL-OPEN AT THE WRITE PATH. Nothing previously stopped a
  --    retired application from being provisioned, or an existing row for one from
  --    being switched back on.
  if not exists (select 1 from admin.application a where a.application_id = new.application_id and a.status = true) then
    raise exception 'Application % is not active platform-wide, so it cannot be actively provisioned to organization %.', new.application_id, new.organization_id;
  end if;

  -- ══ 5. POSITION IN THE CANONICAL HIERARCHY ═══════════════════════════════
  -- Resolved through the provider and tenant-root resolvers, never organization_code.
  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'The platform provider organization is not configured, so no application entitlement can be established. Refusing to provision organization %.', new.organization_id;
  end if;

  -- 5a. The provider holds the catalog and answers to no ceiling.
  if new.organization_id = v_provider then
    return new;
  end if;

  v_root := admin.fn_tenant_root_organization_id(new.organization_id);

  -- 5b. Outside the canonical hierarchy — no tenant, therefore no ceiling to bound
  --     it, therefore no active entitlement. Refuse rather than invent one.
  if v_root is null then
    raise exception 'Organization % is not connected to the canonical provider hierarchy, so its application entitlement cannot be established. Attach it under the provider first.', new.organization_id;
  end if;

  -- 5c. A tenant root IS the ceiling. Whether it SHOULD hold this application is an
  --     authorization question, already answered by the RLS policies on this table.
  if v_root = new.organization_id then
    return new;
  end if;

  -- ══ 6. DESCENDANT: WITHIN THE TENANT CEILING ═════════════════════════════
  -- ⚠️ CROSS-TENANT ALLOCATION IS NOT REJECTED HERE — IT IS UNREPRESENTABLE. The
  --    ceiling is read from the row's OWN structural tenant root, computed from the
  --    hierarchy, never passed in. There is no parameter through which a caller
  --    could name a different tenant's entitlement, so "Tenant A grants APP-X to a
  --    Tenant B descendant" has no expression in this design: that descendant's root
  --    is B, and B's row is what gets consulted.
  if not exists (
    select 1 from admin.organization_application root_oa
    where root_oa.organization_id = v_root
      and root_oa.application_id  = new.application_id
      and root_oa.status = true
  ) then
    raise exception 'Application % is not within the entitlement of tenant root % , so it cannot be actively provisioned to descendant organization %. Provision it to the tenant root first.', new.application_id, v_root, new.organization_id;
  end if;

  return new;
end;
$function$;

revoke all on function admin.fn_protect_organization_application_scope() from public;
revoke all on function admin.fn_protect_organization_application_scope() from anon;
revoke all on function admin.fn_protect_organization_application_scope() from authenticated;
revoke all on function admin.fn_protect_organization_application_scope() from service_role;

comment on function admin.fn_protect_organization_application_scope() is
  'Structural write guard for admin.organization_application. Never inspects the caller: actor authorization stays in the table''s four RLS policies, because onboarding provisions a new tenant as a SECURITY DEFINER routine before its caller holds any role. Rows ENTERING the active state must name an existing active organization and an active application, and a descendant must be within its tenant root''s active entitlement. Inactive rows are historical configuration and are always allowed. Trigger function: not executable by any client role.';

create trigger trg_protect_organization_application_scope
  before insert or update on admin.organization_application
  for each row execute function admin.fn_protect_organization_application_scope();

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — THE UNIQUENESS GUARANTEE.
--
-- ⚠️ A UNIQUE INDEX, NOT A UNIQUE CONSTRAINT, AND NOT CONCURRENTLY. The repository
--    has no convention requiring a named constraint here, and an index keeps the
--    rollback a single clean DROP INDEX that cannot disturb the table's existing
--    uuid primary key. CREATE INDEX CONCURRENTLY cannot run inside a transaction
--    block, and this migration is one transaction on purpose — the table is small
--    and the brief ACCESS EXCLUSIVE lock is the right trade for atomicity.
--
--    PART 1 P3 has already refused if any duplicate pair exists, so this cannot be
--    the statement that discovers a data problem.
-- ═══════════════════════════════════════════════════════════════════════════════
create unique index uq_organization_application_organization_application
  on admin.organization_application (organization_id, application_id);

comment on index admin.uq_organization_application_organization_application is
  'One provisioning row per (organization, application). Before M-H this was enforced only inside fn_save_organization_application, on its INSERT branch, so every other writer could duplicate freely.';

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 5 — POST-CONDITIONS.
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_eff  text := 'admin.fn_effective_organization_application(bigint,bigint)';
  v_grd  text := 'admin.fn_protect_organization_application_scope()';
  v_bad  text;
  v_txt  text;
  v_n    integer;
begin
  -- ── Q1. Exactly the two reviewed definitions ──────────────────────────────
  select string_agg(q.line, E'\n') into v_bad from (
    select e.sig || ': expected ' || e.h || ', found ' ||
           coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT') as line
    from (values (v_eff, '24f5040133fb'), (v_grd, '15126c4ae940')) e(sig, h)
    where to_regprocedure(e.sig) is null
       or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) is distinct from e.h
    order by e.sig) q;
  if v_bad is not null then
    raise exception E'POST-CONDITION Q1 FAILED: the M-H objects are not the reviewed ones:\n%', v_bad;
  end if;

  -- ── Q2. Both are closed to every client role ──────────────────────────────
  select string_agg(q.line, '; ') into v_bad from (
    select e.sig || ' is executable by ' || e.role as line
    from (values (v_eff),(v_grd)) s(sig)
    cross join (values ('public'),('anon'),('authenticated'),('service_role')) r(role)
    cross join lateral (select s.sig as sig, r.role as role) e
    where has_function_privilege(e.role, e.sig, 'EXECUTE')) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q2 FAILED: %', v_bad;
  end if;

  -- ── Q3. Posture: STABLE / SECURITY DEFINER / postgres / pinned search_path ─
  select case when p.prosecdef then '' else 'helper is not SECURITY DEFINER; ' end
         || case when p.provolatile = 's' then '' else 'helper is not STABLE; ' end
         || case when pg_get_userbyid(p.proowner) = 'postgres' then '' else 'helper owner is ' || pg_get_userbyid(p.proowner) || '; ' end
         || case when coalesce(array_to_string(p.proconfig, ','), '') = 'search_path=admin, pg_temp' then '' else 'helper search_path is ' || coalesce(array_to_string(p.proconfig, ','), '(unpinned)') || '; ' end
         || case when p.prorettype = 'boolean'::regtype then '' else 'helper returns ' || p.prorettype::regtype::text || '; ' end
    into v_txt
  from pg_proc p where p.oid = to_regprocedure(v_eff);
  if coalesce(v_txt, 'helper missing') <> '' then
    raise exception 'POST-CONDITION Q3 FAILED: %', v_txt;
  end if;

  select case when p.prosecdef then '' else 'guard is not SECURITY DEFINER; ' end
         || case when pg_get_userbyid(p.proowner) = 'postgres' then '' else 'guard owner is ' || pg_get_userbyid(p.proowner) || '; ' end
         || case when coalesce(array_to_string(p.proconfig, ','), '') = 'search_path=admin, pg_temp' then '' else 'guard search_path is ' || coalesce(array_to_string(p.proconfig, ','), '(unpinned)') || '; ' end
         || case when p.prorettype = 'trigger'::regtype then '' else 'guard returns ' || p.prorettype::regtype::text || '; ' end
    into v_txt
  from pg_proc p where p.oid = to_regprocedure(v_grd);
  if coalesce(v_txt, 'guard missing') <> '' then
    raise exception 'POST-CONDITION Q3 FAILED: %', v_txt;
  end if;

  -- ⚠️ THE GUARD MUST CONTAIN NO ACTOR CHECK. Asserted, not merely intended —
  --    comment-stripped, so the explanation of why it must not is not mistaken for one.
  if regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure(v_grd)), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
     ~ '\m(fn_is_confirmed_administrator|fn_can_access_organization|fn_has_any_interface_privilege|fn_caller_user_id|current_user|session_user)\M|auth\.uid\(\)' then
    raise exception 'POST-CONDITION Q3 FAILED: the structural guard references an actor predicate. It must never do so — onboarding provisions a new tenant before its caller holds any role.';
  end if;

  -- ── Q4. The trigger is attached in the reviewed shape ─────────────────────
  select pg_get_triggerdef(t.oid) into v_txt
  from pg_trigger t
  where t.tgrelid = 'admin.organization_application'::regclass
    and t.tgname = 'trg_protect_organization_application_scope' and not t.tgisinternal;
  if v_txt is null then
    raise exception 'POST-CONDITION Q4 FAILED: trg_protect_organization_application_scope is not attached.';
  end if;
  if v_txt !~ 'BEFORE INSERT OR UPDATE ON admin\.organization_application'
     or v_txt !~ 'FOR EACH ROW EXECUTE FUNCTION admin\.fn_protect_organization_application_scope\(\)' then
    raise exception 'POST-CONDITION Q4 FAILED: the trigger is not the reviewed shape: %', v_txt;
  end if;
  select count(*) into v_n from pg_trigger
  where tgrelid = 'admin.organization_application'::regclass and not tgisinternal;
  if v_n <> 1 then
    raise exception 'POST-CONDITION Q4 FAILED: expected exactly 1 trigger on admin.organization_application, found %.', v_n;
  end if;

  -- ── Q5. The unique guarantee is exactly (organization_id, application_id) ──
  if not exists (
    select 1
    from pg_index x
    join pg_class i on i.oid = x.indexrelid
    join lateral (
      select array_agg(a.attname::text order by k.ord) as key_cols
      from unnest(x.indkey) with ordinality as k(attnum, ord)
      join pg_attribute a on a.attrelid = x.indrelid and a.attnum = k.attnum
    ) c on true
    where x.indrelid = 'admin.organization_application'::regclass
      and i.relname = 'uq_organization_application_organization_application'
      and x.indisunique and x.indisvalid and x.indpred is null and x.indexprs is null
      and c.key_cols = array['organization_id','application_id']
  ) then
    raise exception 'POST-CONDITION Q5 FAILED: the unique index is not a valid, non-partial, non-expression index on exactly (organization_id, application_id).';
  end if;

  -- ── Q6. NOT ONE ROW CHANGED ───────────────────────────────────────────────
  -- ⚠️ M-H IS DDL ONLY. The helper exists; it has not been called. Compared against
  --    the PART 0 snapshot rather than a count, so a swap would also be caught.
  select count(*) into v_n from (
    (select organization_id, application_id, status, is_default from admin.organization_application
     except all select organization_id, application_id, status, is_default from _mh_pre_rows)
    union all
    (select organization_id, application_id, status, is_default from _mh_pre_rows
     except all select organization_id, application_id, status, is_default from admin.organization_application)) d;
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q6 FAILED: % provisioning row(s) differ from the PART 0 snapshot. This migration must not write data.', v_n;
  end if;

  -- ── Q7. Exactly two functions appeared; nothing else moved ────────────────
  select string_agg(q.line, '; ') into v_bad from (
    select a.signature || ' (' || b.def_hash || ' -> ' || a.def_hash || ')' as line
    from _mh_pre b
    join (select p.oid::regprocedure::text as signature,
                 left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
                 coalesce(array_to_string(p.proacl, ' '), '(NULL)') as acl
          from pg_proc p join pg_namespace n on n.oid = p.pronamespace
          where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
    where a.def_hash is distinct from b.def_hash or a.acl is distinct from b.acl
    order by a.signature) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q7 FAILED: existing definitions or ACLs changed: %', v_bad;
  end if;

  select string_agg(a.signature, ', ' order by a.signature) into v_bad
  from (select p.oid::regprocedure::text as signature
        from pg_proc p join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'admin' and p.prokind = 'f') a
  left join _mh_pre b on b.signature = a.signature
  where b.signature is null and a.signature not in (v_eff, v_grd);
  if v_bad is not null then
    raise exception 'POST-CONDITION Q7 FAILED: unexpected new function(s) in admin: %', v_bad;
  end if;

  select string_agg(b.signature, ', ' order by b.signature) into v_bad
  from _mh_pre b
  left join (select p.oid::regprocedure::text as signature
             from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
  where a.signature is null;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q7 FAILED: function(s) disappeared from admin: %', v_bad;
  end if;

  -- ── Q8. The four RLS policies are byte-identical to PART 0 ────────────────
  select string_agg(q.line, '; ') into v_bad from (
    select coalesce(a.polname, b.polname) as line
    from (select p.polname,
                 coalesce(pg_get_expr(p.polqual, p.polrelid), '')      as using_expr,
                 coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '') as check_expr
          from pg_policy p where p.polrelid = 'admin.organization_application'::regclass) a
    full join _mh_pre_pol b on b.polname = a.polname
    where a.using_expr is distinct from b.using_expr or a.check_expr is distinct from b.check_expr
    order by 1) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q8 FAILED: RLS policy/policies changed: %. M-H must not touch actor authorization.', v_bad;
  end if;

  -- ── Q9. The M-D posture survived adding two functions ─────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f' and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q9 FAILED: % admin function(s) are PUBLIC-executable after M-H.', v_n;
  end if;

  raise notice 'M-H applied. Application entitlement is now structurally bounded: the provider holds the catalog, a tenant root is its tenant''s ceiling, and a descendant may hold an application actively only while its tenant root does. Raw provisioning rows and effective entitlement are separate - revoking a tenant root leaves descendant rows in place and makes them ineffective immediately. One provisioning row per (organization, application) is now guaranteed by the database. No row, policy, ACL, existing function or D1-owned object changed.';
end $$;

commit;

notify pgrst, 'reload schema';
