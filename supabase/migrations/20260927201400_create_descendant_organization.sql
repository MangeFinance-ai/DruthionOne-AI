-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260927201400  —  tenant descendant organization creation  (OH-2)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS ADDS
--   admin.fn_create_descendant_organization(
--     bigint, text, text, text, bigint, bigint, bigint, text, text, text) returns jsonb
--
--   One new function. Nothing else is created, altered or dropped. No policy, no
--   trigger, no constraint, no index, no column, no row, no D1-owned object, and no
--   change to any M-F hierarchy function.
--
-- WHY IT EXISTS — THE GAP, NAMED PRECISELY
--   The live INSERT policy on admin.organization authorizes through
--   fn_can_create_organization(parent), which requires fn_can_access_organization on
--   the parent — an EXPLICIT MEMBERSHIP test, hierarchy-blind. A tenant administrator
--   anchored at their tenant root therefore cannot create beneath a descendant they
--   administer but hold no direct row in. Measured on the PG17 fixture while authoring:
--
--       caller anchored at ORG_A (2), administering 2 -> 3 -> 4
--       fn_has_interface_privilege_in_org(2, {ORGANIZATIONS}, 'CREATE') = TRUE
--       fn_has_interface_privilege_in_org(3, {ORGANIZATIONS}, 'CREATE') = FALSE   <- the gap
--
--   Both answers are correct for what those primitives mean. OH-2 does not change
--   either of them; it composes them in the one place a composition is safe.
--
-- ⚠️ THIS IS NOT A TENANT-ROOT CREATION PATH, STRUCTURALLY. A NULL parent is refused
--    and the provider is refused as a parent, so a direct child of the provider — which
--    is what a tenant root IS — cannot be produced here. Tenant roots remain the sole
--    responsibility of OH-1's fn_provider_create_organization. No overlap.
--
-- THE AUTHORIZATION MODEL, IN ONE PARAGRAPH
--   fn_authorized_organizations() is asked whether the requested parent is in the
--   caller's scope and ON WHAT BASIS, because it returns both the scope_source and the
--   ANCHOR the row was admitted by. PROVIDER is re-confirmed against
--   fn_is_confirmed_administrator(). ADMIN_ANCHOR and SUBTREE require
--   ORGANIZATIONS/CREATE AT THE ANCHOR, not at the parent — asking at the parent is
--   exactly the hierarchy-blind question that creates the gap above. MEMBERSHIP is
--   refused outright: a plain user_organization row is visibility, never authority.
--
-- ⚠️ M-B'S NON-CIRCULARITY INVARIANT IS PRESERVED, NOT WORKED AROUND. The privilege
--    oracle is still only ever called with an organization the caller already holds a
--    direct row in, because anchors are derived from the caller's own user_organization
--    and user_role rows. This composition is therefore acyclic — and it lives in a
--    SECURITY DEFINER RPC precisely because putting it in an RLS policy would have
--    layer 1 calling layer 2 and reopen the unbounded mutual recursion D2-00c found.
--
-- ⚠️ M-F IS NOT DUPLICATED, AND ALSO CANNOT HELP HERE. trg_protect_organization_hierarchy
--    is BEFORE UPDATE OF parent_organization_id, status — it does not fire on INSERT at
--    all. So the structural rules this function enforces at insert time (parent active,
--    parent canonical, result in the parent's tenant) are not a second copy of M-F's
--    rules; they are the insert-side rules M-F has never covered. Closing INSERT
--    structurally for every writer is OH-5, deliberately not this slice.
--
-- ⚠️ organization_type IS WRITTEN EXPLICITLY, UNLIKE M-G. The live primitive
--    fn_create_tenant_organization accepts p_organization_type and omits the column
--    from its INSERT list, so the argument is silently discarded. This function
--    validates and writes it. Preflight G pins the live CHECK to exactly
--    'OPERATING_ENTITY', so widening that constraint fails the preflight and forces a
--    look at this function rather than silently rejecting a newly-legal value.
--
-- WHAT IT DOES NOT DO — asserted in PART 4, not merely intended
--   no user, no role, no membership, no user_context, no application provisioning, no
--   invitation or activation object, no Auth object. Nothing D1 owns is written.
--   It accepts no status, display_order, tenant root, provider, caller or application
--   argument; status is forced true and display_order is computed per sibling group.
--
-- POSTURE
--   owner postgres · SECURITY DEFINER · VOLATILE · SET search_path = admin, pg_temp
--   ACL after PART 3: postgres=X/postgres authenticated=X/postgres
--
-- ⚠️ SUPABASE GRANTS PUBLIC AND service_role EXECUTE AT CREATE TIME, WITH NO GRANT
--    STATEMENT ANYWHERE. Measured again on the fixture for this function: proacl
--    immediately after CREATE was `=X/postgres postgres=X/postgres service_role=X/postgres`
--    (`=X/postgres` is PUBLIC). PART 3 revokes it; PART 4 refuses to finish while any
--    of the three can still execute.
--
-- CONSUMES (pinned in PART 1 where OH-2 depends on the body, presence-only otherwise)
--   fn_provider_organization_id            M-A  — to refuse the provider as a parent
--   fn_tenant_root_organization_id         M-F  — pinned c18594894495; the tenant answer
--   fn_authorized_organizations            M-B  — scope and anchor
--   fn_has_interface_privilege_in_org      M-B layer 1 — CREATE at the anchor
--   fn_is_confirmed_administrator          M-E  — the provider arm
--   fn_caller_user_id                      M-C  — caller derivation
--
-- ⚠️ OH-2 BECOMES THE 13th REVIEWED CONSUMER OF fn_provider_organization_id. Three
--    exact-consumer assertions currently pin 12 and will read red until they are
--    updated: platform_provider_identity_verify checks 28 and 31, and
--    canonical_tenant_creation_verify check 36. This migration does not edit them —
--    that is a reported, separate step, exactly as the 11 -> 12 update was for OH-1.
--
-- Reversible: supabase/rollbacks/20260927201400_create_descendant_organization_rollback.sql
-- Verified by: supabase/probes/create_descendant_organization_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 0 — BASELINE CAPTURE, so PART 4 tests "unchanged" rather than "equal to a
-- literal I typed".
-- ═════════════════════════════════════════════════════════════════════════════

create temp table _oh2_fn_before on commit drop as
select p.oid::regprocedure::text                                     as sig,
       left(md5(replace(replace(pg_get_functiondef(p.oid), chr(13) || chr(10), chr(10)),
                        chr(13), chr(10))), 12)                      as hash_,
       pg_get_userbyid(p.proowner)                                   as owner_,
       p.prosecdef                                                   as secdef,
       coalesce(array_to_string(p.proacl, ' '), '(null)')            as acl
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f'
  and p.proname in ('fn_provider_organization_id', 'fn_tenant_root_organization_id',
                    'fn_authorized_organizations', 'fn_has_interface_privilege_in_org',
                    'fn_effective_interface_privileges', 'fn_is_confirmed_administrator',
                    'fn_caller_user_id', 'fn_can_create_organization',
                    'fn_can_access_organization', 'fn_create_tenant_organization',
                    'fn_provider_create_organization', 'fn_protect_organization_hierarchy',
                    'fn_complete_organization_onboarding');

create temp table _oh2_pol_before on commit drop as
select p.polname, p.polcmd::text as cmd,
       coalesce(pg_get_expr(p.polqual, p.polrelid), '')      as qual,
       coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '') as with_check
from pg_policy p where p.polrelid = 'admin.organization'::regclass;

create temp table _oh2_trg_before on commit drop as
select t.tgname, t.tgtype, t.tgenabled, pg_get_triggerdef(t.oid) as def
from pg_trigger t
where t.tgrelid = 'admin.organization'::regclass and not t.tgisinternal;

create temp table _oh2_con_before on commit drop as
select c.conname, c.contype::text as contype, pg_get_constraintdef(c.oid) as def
from pg_constraint c where c.conrelid = 'admin.organization'::regclass;

create temp table _oh2_rows_before on commit drop as
select (select count(*) from admin.organization)                                      as organizations,
       (select count(*) from admin.organization where parent_organization_id is null) as roots,
       (select count(*) from admin.organization_application)                          as organization_applications,
       (select count(*) from admin.app_user)                                          as app_users,
       (select count(*) from admin.user_organization)                                 as user_organizations,
       (select count(*) from admin.user_role)                                         as user_roles,
       (select count(*) from admin.user_context)                                      as user_contexts;


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 1 — PREFLIGHT.
--
-- ⚠️ HASHES ARE PINNED ONLY WHERE OH-2 DEPENDS ON THE BODY'S BEHAVIOUR, not as
--    decoration. fn_tenant_root_organization_id is pinned because the whole
--    same-tenant guarantee is that function's answer. fn_authorized_organizations is
--    NOT pinned: OH-2 depends on its CONTRACT (one row per organization, carrying
--    scope_source and anchor_organization_id), which is asserted structurally below —
--    pinning the body would turn any future scope improvement into a false alarm.
-- ═════════════════════════════════════════════════════════════════════════════
do $preflight$
declare
  v_target   text := 'admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text)';
  v_hash     text;
  v_provider bigint;
  v_roots    bigint;
  v_root_id  bigint;
  v_n        integer;
  v_txt      text;
begin
  -- ── A. the primitives this function calls all exist ───────────────────────
  select string_agg(e.sig, ', ' order by e.sig) into v_txt
  from (values ('admin.fn_provider_organization_id()'),
               ('admin.fn_tenant_root_organization_id(bigint)'),
               ('admin.fn_authorized_organizations()'),
               ('admin.fn_has_interface_privilege_in_org(bigint,text[],text)'),
               ('admin.fn_is_confirmed_administrator()'),
               ('admin.fn_caller_user_id()')) e(sig)
  where to_regprocedure(e.sig) is null;
  if v_txt is not null then
    raise exception 'PREFLIGHT A FAILED: missing dependency: %. Nothing was changed.', v_txt;
  end if;

  -- ── B. the M-F tenant resolver is the reviewed body ───────────────────────
  -- Pinned because the same-tenant guarantee IS this function's answer, both before
  -- the insert and after it.
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_tenant_root_organization_id(bigint)')), chr(13) || chr(10), chr(10)),
                          chr(13), chr(10))), 12) into v_hash;
  if v_hash is distinct from 'c18594894495' then
    raise exception 'PREFLIGHT B FAILED: fn_tenant_root_organization_id is % but OH-2 was authored against c18594894495. Re-read the body before proceeding. Nothing was changed.', coalesce(v_hash, 'UNREADABLE');
  end if;

  -- ── C. the scope primitive returns the CONTRACT OH-2 relies on ────────────
  -- ⚠️ THE ANCHOR COLUMN IS THE ENTIRE BASIS OF THE AUTHORIZATION MODEL. Without
  --    anchor_organization_id there is nowhere safe to ask the privilege question, so
  --    its absence is a hard stop rather than a degraded mode.
  select string_agg(c.col, ', ' order by c.col) into v_txt
  from (values ('organization_id'), ('scope_source'), ('anchor_organization_id')) c(col)
  where not exists (
    select 1
    from pg_proc p, unnest(p.proargnames, p.proargmodes) as a(argname, argmode)
    where p.oid = to_regprocedure('admin.fn_authorized_organizations()')
      and a.argmode = 't' and a.argname = c.col);
  if v_txt is not null then
    raise exception 'PREFLIGHT C FAILED: fn_authorized_organizations() does not return %. OH-2 authorizes through the scope row and its anchor; without them there is no safe place to ask the privilege question. Nothing was changed.', v_txt;
  end if;

  -- ── D. admin.organization accepts the columns this function writes ────────
  select string_agg(c.col, ', ' order by c.col) into v_txt
  from (values ('organization_code'), ('organization_name'), ('organization_type'),
               ('parent_organization_id'), ('country_id'), ('state_id'), ('city_id'),
               ('time_zone'), ('currency_code'), ('currency_symbol'),
               ('display_order'), ('status')) c(col)
  where not exists (select 1 from pg_attribute a
                    where a.attrelid = 'admin.organization'::regclass
                      and a.attname = c.col and a.attnum > 0 and not a.attisdropped);
  if v_txt is not null then
    raise exception 'PREFLIGHT D FAILED: admin.organization has no column(s) %. Nothing was changed.', v_txt;
  end if;

  -- ── E. provider and root state is canonical ───────────────────────────────
  -- Resolved through the marker, never through organization_code.
  select admin.fn_provider_organization_id() into v_provider;
  if v_provider is null then
    raise exception 'PREFLIGHT E FAILED: fn_provider_organization_id() returned NULL — no provider is designated. Nothing was changed.';
  end if;
  select count(*) into v_roots from admin.organization where parent_organization_id is null;
  if v_roots <> 1 then
    raise exception 'PREFLIGHT E FAILED: % organizations have a NULL parent; exactly 1 was expected. Nothing was changed.', v_roots;
  end if;
  select organization_id into v_root_id from admin.organization where parent_organization_id is null;
  if v_root_id is distinct from v_provider then
    raise exception 'PREFLIGHT E FAILED: the only NULL-parent organization is % but the designated provider is %. Nothing was changed.', v_root_id, v_provider;
  end if;

  -- ── F. organization_code uniqueness is still guaranteed ───────────────────
  -- ⚠️ THE DUPLICATE-CODE REFUSAL IN THE BODY IS PROCEDURAL. The advisory lock
  --    serializes it against the other hierarchy writers, but the UNIQUE index is what
  --    makes it a guarantee rather than a convention. OH-2 exposes creation to a
  --    browser button, so this refuses to install without it.
  if not exists (
    select 1 from pg_index x
    join pg_attribute a on a.attrelid = x.indrelid and a.attnum = x.indkey[0]
                       and a.attname = 'organization_code'
    where x.indrelid = 'admin.organization'::regclass
      and x.indisunique and x.indisvalid and x.indisready
      and x.indnkeyatts = 1 and x.indexprs is null and x.indpred is null
  ) then
    raise exception 'PREFLIGHT F FAILED: no table-wide single-column UNIQUE index on admin.organization.organization_code. Nothing was changed.';
  end if;

  -- ── G. the organization_type CHECK still permits exactly OPERATING_ENTITY ─
  -- ⚠️ THIS IS WHY THE FUNCTION CAN SAFELY HARDCODE ONE ACCEPTED VALUE. If the
  --    constraint is widened later, this preflight fails and someone reads the
  --    function — instead of the function silently rejecting a value the table would
  --    now happily store.
  select string_agg(pg_get_constraintdef(c.oid), ' | ') into v_txt
  from pg_constraint c
  where c.conrelid = 'admin.organization'::regclass and c.contype = 'c'
    and pg_get_constraintdef(c.oid) ~ '\morganization_type\M';
  if v_txt is null then
    raise exception 'PREFLIGHT G FAILED: no CHECK constraint governs organization_type. OH-2 validates the argument against a pinned single legal value and will not install where the table disagrees. Nothing was changed.';
  end if;
  if v_txt !~ 'OPERATING_ENTITY' or v_txt ~* '\min\s*\(' then
    raise exception 'PREFLIGHT G FAILED: the organization_type CHECK is now (%), which is not the single-value constraint OH-2 was authored against. Revisit the validation in the function body before installing. Nothing was changed.', v_txt;
  end if;

  -- ── H. the M-F hierarchy trigger is attached and enabled ──────────────────
  -- OH-2 does not modify it and does not duplicate it; it is asserted present so the
  -- UPDATE-side protection is known to still exist alongside the new INSERT path.
  if not exists (select 1 from pg_trigger t
                 where t.tgrelid = 'admin.organization'::regclass
                   and t.tgname = 'trg_protect_organization_hierarchy'
                   and not t.tgisinternal and t.tgenabled = 'O') then
    raise exception 'PREFLIGHT H FAILED: trg_protect_organization_hierarchy is not attached and enabled on admin.organization. Nothing was changed.';
  end if;

  -- ── I. nothing already occupies the name ──────────────────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.proname = 'fn_create_descendant_organization';
  if v_n > 0 then
    select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_txt
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'admin' and p.proname = 'fn_create_descendant_organization';
    raise exception 'PREFLIGHT I FAILED: admin.fn_create_descendant_organization already exists (%). This migration creates it and will not adopt an object it did not create. Run the OH-2 rollback first if this is a re-apply. Nothing was changed.', v_txt;
  end if;

  -- ── J. the three Supabase client roles exist ──────────────────────────────
  if to_regrole('anon') is null or to_regrole('authenticated') is null or to_regrole('service_role') is null then
    raise exception 'PREFLIGHT J FAILED: one of anon / authenticated / service_role does not exist, so PART 3 could not normalize the ACL. Nothing was changed.';
  end if;

  raise notice 'Preflight passed: every dependency present, fn_tenant_root_organization_id at c18594894495, the scope contract carries scope_source and anchor_organization_id, organization_type is still a single-value CHECK, exactly one NULL-parent organization and it is the provider (%), code uniqueness intact, M-F trigger attached, no fn_create_descendant_organization in the way.', v_provider;
end
$preflight$;


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 2 — THE FUNCTION.
--
-- CREATE, not CREATE OR REPLACE. Preflight I has established nothing of this name
-- exists; a plain CREATE makes accidental adoption impossible rather than unlikely.
-- ═════════════════════════════════════════════════════════════════════════════

create function admin.fn_create_descendant_organization(
  p_parent_organization_id bigint,
  p_organization_code text,
  p_organization_name text,
  p_organization_type text,
  p_country_id bigint,
  p_state_id bigint,
  p_city_id bigint,
  p_time_zone text,
  p_currency_code text,
  p_currency_symbol text
)
returns jsonb
language plpgsql
volatile
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_user_id       bigint;
  v_provider      bigint;
  v_tenant_root   bigint;
  v_scope_source  text;
  v_anchor        bigint;
  v_authorized    boolean := false;
  v_code          text;
  v_name          text;
  v_type          text;
  v_display_order integer;
  v_org_id        bigint;
  v_result        jsonb;
begin
  -- ── 1. THE CALLER IS DERIVED, NEVER SUPPLIED ──────────────────────────────
  -- ⚠️ SECURITY DEFINER DOES NOT CHANGE auth.uid(). It comes from the request's JWT
  --    GUC, not the session role, so every helper below still resolves the human who
  --    made the call even though this body executes as postgres. That is why no
  --    caller id, provider id or tenant root id appears in the signature: each would
  --    be a claim the caller gets to make about themselves.
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  -- ── 2. A PARENT IS REQUIRED, AND IT IS NEVER THE PROVIDER ─────────────────
  -- ⚠️ THIS IS THE WHOLE NON-OVERLAP WITH OH-1. A direct child of the provider IS a
  --    tenant root; creating one is provider-assisted work and belongs to
  --    fn_provider_create_organization. Refusing a NULL parent and refusing the
  --    provider as parent is what makes it structurally impossible for this function
  --    to mint a tenant root or a second platform root.
  if p_parent_organization_id is null then
    raise exception 'A parent organization is required. Tenant roots are created through the provider-assisted path, not here.';
  end if;

  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'The platform provider organization is not configured. Refusing to place an organization in a hierarchy with no canonical root.';
  end if;

  if p_parent_organization_id = v_provider then
    raise exception 'The platform provider organization cannot be the parent here. A direct child of the provider is a tenant root, which is created through the provider-assisted path.';
  end if;

  -- ── 3. THE PARENT MUST EXIST, BE ACTIVE, AND BE CANONICAL ─────────────────
  if not exists (select 1 from admin.organization o
                 where o.organization_id = p_parent_organization_id and o.status = true) then
    raise exception 'Parent organization % does not exist or is not active.', p_parent_organization_id;
  end if;

  -- ⚠️ A NULL TENANT ROOT IS THE SIGNATURE OF AN ORPHAN SUBTREE — an organization
  --    that is not connected to the canonical provider hierarchy at all. M-F refuses
  --    to reparent those, and this refuses to grow them. Note the provider's own
  --    tenant root is also NULL, so this check would catch the provider too; the
  --    explicit check above exists only to give that case its own message.
  v_tenant_root := admin.fn_tenant_root_organization_id(p_parent_organization_id);
  if v_tenant_root is null then
    raise exception 'Parent organization % is not connected to the canonical provider hierarchy. Refusing to create an organization inside a subtree that has no tenant root.', p_parent_organization_id;
  end if;

  -- ── 4. AUTHORIZATION ──────────────────────────────────────────────────────
  -- ⚠️ TWO DIFFERENT QUESTIONS, ASKED OF TWO DIFFERENT PRIMITIVES, IN ORDER.
  --
  --    (a) IS THE PARENT IN THE CALLER'S SCOPE, AND ON WHAT BASIS?
  --        fn_authorized_organizations() answers both at once. It returns at most one
  --        row per organization, with a deterministic precedence
  --        (PROVIDER > ADMIN_ANCHOR > SUBTREE > MEMBERSHIP), and — crucially — the
  --        ANCHOR the row was admitted by.
  --
  --    (b) DOES THE CALLER HOLD ORGANIZATIONS/CREATE FOR THAT BASIS?
  --        fn_has_interface_privilege_in_org is exact-match and hierarchy-blind by
  --        M-B's layer-1 rule. Asking it about the PARENT would defeat the entire
  --        point of this function: a tenant administrator anchored at their tenant
  --        root holds no direct row on a descendant, so the answer there is false
  --        even though they demonstrably administer the whole subtree. It is asked
  --        about the ANCHOR instead — the organization the caller does hold a direct
  --        row in, and the one whose administration the subtree hangs off.
  --
  -- ⚠️ THE ORACLE IS STILL NEVER CALLED WITH AN ORGANIZATION THE CALLER HAS NO ROW
  --    IN. That is M-B's non-circularity invariant, and anchors satisfy it by
  --    construction — fn_authorized_organizations derives them from the caller's own
  --    user_organization and user_role rows. This composition therefore adds no new
  --    recursion risk, which is also why it lives in a SECURITY DEFINER RPC and not
  --    in an RLS policy, where layer 1 calling layer 2 would reopen the loop.
  select s.scope_source, s.anchor_organization_id
    into v_scope_source, v_anchor
  from admin.fn_authorized_organizations() s
  where s.organization_id = p_parent_organization_id;

  if v_scope_source is null then
    raise exception 'You are not authorized to administer organization %.', p_parent_organization_id;
  end if;

  if v_scope_source = 'PROVIDER' then
    -- The caller sees everything because they are a confirmed Platform Administrator.
    -- Re-asked directly rather than inferred from the label.
    v_authorized := coalesce(admin.fn_is_confirmed_administrator(), false);

  elsif v_scope_source in ('ADMIN_ANCHOR', 'SUBTREE') then
    -- ADMIN_ANCHOR: the anchor IS the parent, so this is the exact-match test.
    -- SUBTREE:      the anchor is the administered ancestor the parent descends from.
    if v_anchor is null then
      raise exception 'Organization % is in your scope as % but names no anchor. Refusing to create beneath a scope row that cannot be attributed.', p_parent_organization_id, v_scope_source;
    end if;
    v_authorized := coalesce(
      admin.fn_has_interface_privilege_in_org(v_anchor, array['ORGANIZATIONS'], 'CREATE'), false);

  elsif v_scope_source = 'MEMBERSHIP' then
    -- ⚠️ MEMBERSHIP IS VISIBILITY, NOT AUTHORITY. A plain user_organization row makes
    --    an organization visible and confers no administrative privilege whatsoever.
    --    If this arm ever granted creation, every member of every tenant could grow
    --    the hierarchy. It is named explicitly rather than left to fall through a
    --    default, so the refusal is a decision in the code and not an accident of
    --    control flow.
    v_authorized := false;

  else
    -- ⚠️ AN UNRECOGNISED SCOPE ARM FAILS CLOSED, LOUDLY. If fn_authorized_organizations
    --    ever grows a new scope_source, a bare `else false` would deny it silently and
    --    whoever added the arm would be left guessing. Refusing by name says which
    --    arm nobody has reviewed for creation authority yet.
    raise exception 'Organization % is in your scope as an unrecognised scope source (%). Refusing to create beneath a scope arm that has not been reviewed for creation authority.', p_parent_organization_id, v_scope_source;
  end if;

  if not v_authorized then
    raise exception 'You are not authorized to create organizations under organization %.', p_parent_organization_id;
  end if;

  -- ── 5. NORMALIZATION AND REQUIRED FIELDS ──────────────────────────────────
  -- ⚠️ NORMALISED IDENTICALLY TO fn_create_tenant_organization AND
  --    fn_complete_organization_onboarding: upper(btrim()) on the code, btrim() on the
  --    name, nullif(btrim(coalesce(...,'')),'') on the optional text. Three creation
  --    paths that normalize differently produce three different ideas of what a
  --    duplicate is.
  v_code := upper(btrim(coalesce(p_organization_code, '')));
  if v_code = '' then
    raise exception 'Organization code is required.';
  end if;

  v_name := btrim(coalesce(p_organization_name, ''));
  if v_name = '' then
    raise exception 'Organization name is required.';
  end if;

  if p_country_id is null or p_state_id is null or p_city_id is null then
    raise exception 'Country, state, and city are required.';
  end if;

  -- ⚠️ organization_type IS WRITTEN EXPLICITLY HERE, DELIBERATELY UNLIKE M-G. The
  --    live primitive accepts p_organization_type and omits the column from its
  --    INSERT list, so the argument is silently discarded and the column takes its
  --    default. That is invisible today only because the live CHECK admits exactly
  --    one value. This function validates the argument and writes the column, so the
  --    day a second type is permitted the caller's choice is honoured rather than
  --    dropped. The accepted set is pinned to the live CHECK, and the migration's
  --    preflight asserts that the CHECK still permits only OPERATING_ENTITY — so if
  --    the constraint is ever widened, the preflight says this function needs
  --    revisiting instead of silently rejecting a now-legal value.
  v_type := upper(btrim(coalesce(p_organization_type, '')));
  if v_type = '' then
    v_type := 'OPERATING_ENTITY';
  end if;
  if v_type <> 'OPERATING_ENTITY' then
    raise exception 'Organization type % is not permitted. This platform currently allows only OPERATING_ENTITY.', v_type;
  end if;

  -- ── 6. THE WRITE ──────────────────────────────────────────────────────────
  -- ⚠️ THE SAME ADVISORY KEY M-F AND M-G USE (4924017023110001), ON PURPOSE. One
  --    shared key across every hierarchy writer means there is exactly one lock to
  --    acquire and therefore no lock-ordering problem between them. It is taken
  --    BEFORE the duplicate-code read and before max(display_order) is read, so both
  --    are serialized against concurrent creations rather than racing them.
  --
  -- ⚠️ AND THE UNIQUE INDEX IS STILL THE REAL GUARANTEE. The duplicate check below is
  --    procedural; it produces the message a person should see. If it were ever the
  --    only protection, two sessions that somehow skipped this lock would both pass
  --    it. The migration's preflight refuses to install this function on a database
  --    where the UNIQUE index on organization_code is missing.
  perform pg_advisory_xact_lock(4924017023110001);

  if exists (select 1 from admin.organization o where o.organization_code = v_code) then
    raise exception 'Organization code % is already in use.', v_code;
  end if;

  -- display_order is per sibling group — among the CHOSEN PARENT's children, not
  -- platform-wide. The caller does not supply it and cannot influence it.
  select coalesce(max(o.display_order), 0) + 1
    into v_display_order
  from admin.organization o
  where o.parent_organization_id = p_parent_organization_id;

  insert into admin.organization (
    organization_code, organization_name, organization_type, parent_organization_id,
    country_id, state_id, city_id,
    time_zone, currency_code, currency_symbol,
    display_order, status
  )
  values (
    v_code, v_name, v_type, p_parent_organization_id,
    p_country_id, p_state_id, p_city_id,
    nullif(btrim(coalesce(p_time_zone, '')), ''),
    nullif(btrim(coalesce(p_currency_code, '')), ''),
    nullif(btrim(coalesce(p_currency_symbol, '')), ''),
    v_display_order, true
  )
  returning organization_id into v_org_id;

  -- ── 7. THE RESULT MUST BE IN THE SAME TENANT, MEASURED AFTER THE FACT ─────
  -- ⚠️ ASSERTED, NOT ASSUMED. The parent's tenant was resolved before the insert; the
  --    new row's tenant is resolved after it, by the same M-F function, and they must
  --    agree. If they ever do not, the hierarchy moved underneath this transaction and
  --    it must not commit a cross-tenant organization just because the INSERT returned
  --    an id.
  if admin.fn_tenant_root_organization_id(v_org_id) is distinct from v_tenant_root then
    raise exception 'Refusing to create organization %: it resolves to tenant root % but its parent % resolves to %.',
      v_org_id,
      coalesce(admin.fn_tenant_root_organization_id(v_org_id)::text, 'NULL'),
      p_parent_organization_id,
      v_tenant_root;
  end if;

  -- ── 8. METADATA FOR THE FRONTEND ──────────────────────────────────────────
  -- Read back from the table, so the caller sees what was stored — including the
  -- normalization applied to the code and the display_order they did not supply.
  select jsonb_build_object(
           'organization_id',             o.organization_id,
           'organization_code',           o.organization_code,
           'organization_name',           o.organization_name,
           'organization_type',           o.organization_type,
           'parent_organization_id',      o.parent_organization_id,
           'tenant_root_organization_id', admin.fn_tenant_root_organization_id(o.organization_id),
           'status',                      o.status,
           'display_order',               o.display_order
         )
    into v_result
  from admin.organization o
  where o.organization_id = v_org_id;

  if v_result is null then
    raise exception 'The organization was created (id %) but could not be read back.', v_org_id;
  end if;

  return v_result;
end
$function$;

comment on function admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text) is
  'Creates an organization beneath an existing organization inside a canonical tenant. Derives the caller from the request; requires the parent to be in the caller''s authorized scope and ORGANIZATIONS/CREATE at the ANCHOR that scope row was admitted by, so a tenant administrator can create beneath descendants they administer without holding a membership row on each one. MEMBERSHIP-only scope is refused. Refuses a NULL parent and refuses the provider as parent, so it can never produce a tenant root — that is fn_provider_create_organization. Forces status true, computes display_order per sibling group under an advisory lock, writes organization_type explicitly, and asserts the result lands in the parent''s tenant. Creates no user, role, membership or application provisioning, and touches no D1-owned object. EXECUTE is granted to authenticated; the authorization in the body, not the grant, is what decides.';


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 3 — ACL NORMALIZATION.
--
-- ⚠️ NOT BOILERPLATE. Measured on the fixture for THIS function: proacl immediately
--    after the CREATE above was `=X/postgres postgres=X/postgres service_role=X/postgres`
--    with no GRANT anywhere in this file. `=X/postgres` is PUBLIC. Schema DEFAULT
--    PRIVILEGES hand that out at CREATE time, so every REVOKE below removes a
--    privilege that genuinely exists at this point in the transaction.
--
-- authenticated is revoked and re-granted so the final ACL is exactly what this file
-- says, not a merge with whatever the defaults happened to include.
-- ═════════════════════════════════════════════════════════════════════════════

revoke all on function admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text) from public;
revoke all on function admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text) from anon;
revoke all on function admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text) from service_role;
revoke all on function admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text) from authenticated;

grant execute on function admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text) to authenticated;


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 4 — POST-CONDITIONS. Every claim in the header is measured.
-- ═════════════════════════════════════════════════════════════════════════════
do $post$
declare
  v_target text := 'admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text)';
  v_oid    oid;
  v_body   text;
  v_txt    text;
  v_n      integer;
begin
  -- ── Q1. it exists with the intended posture ───────────────────────────────
  v_oid := to_regprocedure(v_target);
  if v_oid is null then
    raise exception 'POST-CONDITION Q1 FAILED: % was not created.', v_target;
  end if;

  select case when pg_get_userbyid(p.proowner) <> 'postgres' then 'owner is ' || pg_get_userbyid(p.proowner)
              when not p.prosecdef                           then 'not SECURITY DEFINER'
              when p.provolatile <> 'v'                      then 'not VOLATILE'
              when p.prorettype <> 'jsonb'::regtype          then 'does not return jsonb'
              when p.pronargs <> 10                          then 'does not take 10 arguments'
              when coalesce(array_to_string(p.proconfig, ','), '') !~ 'search_path=admin, pg_temp'
                                                             then 'search_path is not pinned to admin, pg_temp'
              else null end
    into v_txt
  from pg_proc p where p.oid = v_oid;
  if v_txt is not null then
    raise exception 'POST-CONDITION Q1 FAILED: %.', v_txt;
  end if;

  -- ── Q2. closed to every client role but authenticated ─────────────────────
  -- Measured with has_function_privilege, not read off the ACL string.
  if has_function_privilege('public', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION Q2 FAILED: PUBLIC can EXECUTE %. The CREATE-time default privileges were not revoked.', v_target;
  end if;
  if has_function_privilege('anon', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION Q2 FAILED: anon can EXECUTE %.', v_target;
  end if;
  if has_function_privilege('service_role', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION Q2 FAILED: service_role can EXECUTE %. The schema default privileges grant this at CREATE time; PART 3 revokes it.', v_target;
  end if;
  if not has_function_privilege('authenticated', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION Q2 FAILED: authenticated cannot EXECUTE %. The one intended grant is missing.', v_target;
  end if;

  -- ── Q3. the body is shaped the way the header claims ──────────────────────
  -- ⚠️ COMMENTS STRIPPED FIRST. This body explains at length what it refuses to do,
  --    and several of those sentences name the very things being searched for.
  select regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                        '--[^' || chr(10) || ']*', ' ', 'g')
    into v_body
  from pg_proc p where p.oid = v_oid;

  select string_agg(e.what, '; ') into v_txt from (
    select 'does not derive the caller'                as what where v_body !~ '\mfn_caller_user_id\M'
    union all
    select 'does not consult the authorized scope'          where v_body !~ '\mfn_authorized_organizations\M'
    union all
    select 'does not test ORGANIZATIONS/CREATE'             where v_body !~ '\mfn_has_interface_privilege_in_org\M'
    union all
    select 'does not resolve the provider'                  where v_body !~ '\mfn_provider_organization_id\M'
    union all
    select 'does not resolve the tenant root'               where v_body !~ '\mfn_tenant_root_organization_id\M'
    union all
    select 'does not take the advisory lock'                where v_body !~ '\mpg_advisory_xact_lock\M'
    union all
    select 'does not write organization_type'               where v_body !~ '\morganization_type\M'
  ) e(what);
  if v_txt is not null then
    raise exception 'POST-CONDITION Q3 FAILED: the body %.', v_txt;
  end if;

  -- ⚠️ THE ANCHOR, NOT THE PARENT. If the privilege question is ever asked about
  --    p_parent_organization_id directly, the gap OH-2 exists to close is back and
  --    tenant administrators silently lose descendant creation again.
  if v_body ~ 'fn_has_interface_privilege_in_org\s*\(\s*p_parent_organization_id' then
    raise exception 'POST-CONDITION Q3 FAILED: ORGANIZATIONS/CREATE is tested at the PARENT. It must be tested at the ANCHOR — testing at the parent is the hierarchy-blind question that makes descendant creation impossible for a tenant administrator.';
  end if;

  -- ── Q3b. the signature accepts nothing the caller must not be able to claim ─
  select coalesce(array_to_string(p.proargnames, ','), '') into v_txt
  from pg_proc p where p.oid = v_oid;
  if v_txt <> 'p_parent_organization_id,p_organization_code,p_organization_name,p_organization_type,p_country_id,p_state_id,p_city_id,p_time_zone,p_currency_code,p_currency_symbol' then
    raise exception 'POST-CONDITION Q3b FAILED: the argument names are (%), not the ten intended.', v_txt;
  end if;
  if v_txt ~ '\mp_provider' or v_txt ~ '\mp_user' or v_txt ~ '\mp_caller'
     or v_txt ~ '\mp_status' or v_txt ~ '\mp_display_order' or v_txt ~ '\mp_tenant'
     or v_txt ~ '\mp_application' then
    raise exception 'POST-CONDITION Q3b FAILED: the signature accepts a provider, caller, status, display_order, tenant or application argument (%).', v_txt;
  end if;

  -- ── Q3c. it writes admin.organization and NOTHING else ────────────────────
  if v_body !~* '\minsert\s+into\s+(admin\.)?organization\M' then
    raise exception 'POST-CONDITION Q3c FAILED: the body does not INSERT admin.organization. OH-2 is the writer for this path.';
  end if;
  if v_body ~* '\m(insert\s+into|update|delete\s+from)\s+(admin\.)?(app_user|user_organization|user_role|user_context|user_creation_request|organization_application|role|organization_role|role_application|role_interface_privilege)\M' then
    raise exception 'POST-CONDITION Q3c FAILED: the body writes a user, role, membership or application-provisioning table. OH-2 creates an organization and nothing else.';
  end if;

  -- ⚠️ IT MUST NOT BE ABLE TO MINT A ROOT. A literal NULL parent in the INSERT, or a
  --    missing provider refusal, would make this a second root-creation path.
  if v_body !~ '\mp_parent_organization_id\s+is\s+null\M' then
    raise exception 'POST-CONDITION Q3c FAILED: the body does not refuse a NULL parent.';
  end if;
  if v_body !~ 'p_parent_organization_id\s*=\s*v_provider' then
    raise exception 'POST-CONDITION Q3c FAILED: the body does not refuse the provider as a parent, so it could create a tenant root.';
  end if;

  -- ── Q4. nothing this slice depends on has moved ───────────────────────────
  select string_agg(b.sig || ' moved (' || b.hash_ || ' -> ' ||
                    coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                                              chr(13), chr(10))), 12), 'ABSENT') || ')', '; ')
    into v_txt
  from _oh2_fn_before b
  where to_regprocedure(b.sig) is null
     or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                         chr(13), chr(10))), 12) is distinct from b.hash_;
  if v_txt is not null then
    raise exception 'POST-CONDITION Q4 FAILED: %. OH-2 creates one function and must change nothing else — least of all an M-F hierarchy function.', v_txt;
  end if;

  select string_agg(b.sig, ', ') into v_txt
  from _oh2_fn_before b
  join pg_proc p on p.oid = to_regprocedure(b.sig)
  where coalesce(array_to_string(p.proacl, ' '), '(null)') is distinct from b.acl
     or pg_get_userbyid(p.proowner) is distinct from b.owner_
     or p.prosecdef is distinct from b.secdef;
  if v_txt is not null then
    raise exception 'POST-CONDITION Q4 FAILED: the ACL, owner or security mode of % changed.', v_txt;
  end if;

  -- ── Q5. admin.organization itself is untouched ────────────────────────────
  select count(*) into v_n from (
    (select polname, cmd, qual, with_check from _oh2_pol_before
     except
     select p.polname, p.polcmd::text, coalesce(pg_get_expr(p.polqual, p.polrelid), ''),
            coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')
     from pg_policy p where p.polrelid = 'admin.organization'::regclass)
    union all
    (select p.polname, p.polcmd::text, coalesce(pg_get_expr(p.polqual, p.polrelid), ''),
            coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')
     from pg_policy p where p.polrelid = 'admin.organization'::regclass
     except
     select polname, cmd, qual, with_check from _oh2_pol_before)) d;
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q5 FAILED: % RLS policy difference(s) on admin.organization. OH-2 changes no policy.', v_n;
  end if;

  select count(*) into v_n from (
    (select tgname, tgtype, tgenabled, def from _oh2_trg_before
     except
     select t.tgname, t.tgtype, t.tgenabled, pg_get_triggerdef(t.oid) from pg_trigger t
     where t.tgrelid = 'admin.organization'::regclass and not t.tgisinternal)
    union all
    (select t.tgname, t.tgtype, t.tgenabled, pg_get_triggerdef(t.oid) from pg_trigger t
     where t.tgrelid = 'admin.organization'::regclass and not t.tgisinternal
     except
     select tgname, tgtype, tgenabled, def from _oh2_trg_before)) d;
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q5 FAILED: % trigger difference(s) on admin.organization. OH-2 changes no trigger.', v_n;
  end if;

  select count(*) into v_n from (
    (select conname, contype, def from _oh2_con_before
     except
     select c.conname, c.contype::text, pg_get_constraintdef(c.oid) from pg_constraint c
     where c.conrelid = 'admin.organization'::regclass)
    union all
    (select c.conname, c.contype::text, pg_get_constraintdef(c.oid) from pg_constraint c
     where c.conrelid = 'admin.organization'::regclass
     except
     select conname, contype, def from _oh2_con_before)) d;
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q5 FAILED: % constraint difference(s) on admin.organization. OH-2 changes no constraint.', v_n;
  end if;

  -- ── Q6. not one row was written, anywhere ─────────────────────────────────
  select string_agg(t.label, ', ') into v_txt
  from _oh2_rows_before b,
       lateral (values
         ('admin.organization',             b.organizations,             (select count(*) from admin.organization)),
         ('admin.organization (roots)',     b.roots,                     (select count(*) from admin.organization where parent_organization_id is null)),
         ('admin.organization_application', b.organization_applications, (select count(*) from admin.organization_application)),
         ('admin.app_user',                 b.app_users,                 (select count(*) from admin.app_user)),
         ('admin.user_organization',        b.user_organizations,        (select count(*) from admin.user_organization)),
         ('admin.user_role',                b.user_roles,                (select count(*) from admin.user_role)),
         ('admin.user_context',             b.user_contexts,             (select count(*) from admin.user_context))
       ) as t(label, before_, after_)
  where t.before_ is distinct from t.after_;
  if v_txt is not null then
    raise exception 'POST-CONDITION Q6 FAILED: the row count changed for %. OH-2 writes no data.', v_txt;
  end if;

  -- ── Q7. M-D posture survives a new function ───────────────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q7 FAILED: % function(s) in schema admin are PUBLIC-executable.', v_n;
  end if;

  -- ── Q8. the resolver consumer count, RECORDED not asserted ────────────────
  -- ⚠️ A NOTICE, DELIBERATELY. OH-2 legitimately becomes a new consumer of
  --    fn_provider_organization_id. Three exact-consumer assertions elsewhere pin the
  --    old number and must be updated as a separate, reported step; failing the
  --    migration over it would be this file enforcing someone else's bookkeeping.
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and p.proname <> 'fn_provider_organization_id'
    and regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                       '--[^' || chr(10) || ']*', ' ', 'g') ~ '\mfn_provider_organization_id\M';
  raise notice 'Recorded: % routines now consume fn_provider_organization_id. The exact-consumer assertions in platform_provider_identity_verify (checks 28, 31) and canonical_tenant_creation_verify (check 36) must be updated to match, as a separate reviewed step.', v_n;

  raise notice 'OH-2 applied. admin.fn_create_descendant_organization created: SECURITY DEFINER, owner postgres, search_path pinned, EXECUTE to authenticated only, PUBLIC/anon/service_role closed. Authorization is scope + ORGANIZATIONS/CREATE at the anchor; MEMBERSHIP-only scope is refused; a NULL parent and the provider as parent are both refused, so no tenant root can be created here. No policy, trigger, constraint or row changed, and no M-F function was touched.';
end
$post$;

commit;
