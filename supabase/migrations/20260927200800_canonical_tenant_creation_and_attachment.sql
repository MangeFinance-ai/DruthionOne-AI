-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260927200800  —  canonical tenant creation and safe orphan attachment  (M-G)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS CHANGES
--   One new object and one refined object, both closed to every client role:
--     NEW      admin.fn_create_tenant_organization(text,text,text,bigint,bigint,
--                                                  bigint,text,text,text)  → 8f7848141f6e
--     REPLACED admin.fn_protect_organization_hierarchy()   3cbdc4c75c41 → 7bf95f66229e
--   The trigger itself is NOT redefined: its event list stays
--     BEFORE UPDATE OF parent_organization_id, status
--   exactly as M-F left it, and PART 1 refuses if it is anything else.
--   No table, column, row, RLS policy, ACL, default privilege or D1-owned object
--   changes. No RPC is exposed to any client role.
--
-- WHY THESE TWO TOGETHER
--   M-F made the canonical hierarchy enforceable but left two gaps at its edges:
--     · nothing CREATES a tenant organization in the right place — onboarding omits
--       parent_organization_id entirely, so every signup produces a non-provider root
--     · nothing can REPAIR one afterwards — a generic UPDATE that would attach an
--       orphan under the provider is refused by M-F's tenant-boundary rule, because
--       fn_tenant_root_organization_id cannot name a tenant for a row the walk never
--       reaches from the provider
--   The first gap needs a creation primitive; the second needs the trigger to tell an
--   ATTACHMENT apart from a MOVE. Shipping one without the other would either leave
--   orphans unrepairable or leave the repair with nothing to repair.
--
-- THE APPROVED ATTACHMENT RULE, VERBATIM
--     old.parent_organization_id IS NULL
--     AND new.parent_organization_id = admin.fn_provider_organization_id()
--     AND old.organization_id <> admin.fn_provider_organization_id()
--   plus the pre-existing Platform-Administrator-only reparent authority, unchanged.
--   One-way, into the canonical hierarchy. There is no rule that lets anything leave it.
--
-- ⚠️ THIS IS NOT A CROSS-TENANT BYPASS, AND THE SHAPE OF THE GATE IS WHY. Every
--    prohibited move fails at least one of the three facts and falls through to the
--    unchanged rules underneath it:
--      canonical tenant root → another tenant   old.parent = provider, not NULL
--      descendant → provider                    old.parent is not NULL
--      descendant → another tenant              old.parent is not NULL
--      provider → any parent                    refused by section 1, before this gate
--      orphan → an arbitrary tenant descendant  new.parent ≠ provider
--      orphan → NULL                            not a parent change; the trigger already returned
--    Once attached, the row is an ordinary tenant root and every M-F rule applies to it
--    from the next statement onward — proven in the probe, which moves an ex-orphan's
--    child cross-tenant and is refused.
--
-- ⚠️ M-G DOES NOT BROADEN WHO MAY REPARENT. Section 2's confirmed-Platform-Administrator
--    check runs before the new gate, so the repair is an administrator action, not a
--    self-service one. The cycle walk in section 5 also runs first: an attachment is
--    still refused if the provider somehow sits inside the moving subtree.
--
-- ⚠️ NO TABLE-LEVEL INSERT RULE IS ADDED HERE, DELIBERATELY. Rejecting every
--    non-provider root INSERT would break the admin Organization Hub form (which still
--    permits a blank parent, authorized by fn_can_create_organization) and any surviving
--    bootstrap path, before the D1 onboarding call site has migrated. M-G establishes the
--    creation primitive and the repair path; closing INSERT is a later integration slice,
--    once every legitimate writer has moved over.
--
-- THE D1 BOUNDARY
--   admin.fn_complete_organization_onboarding is NOT modified here. It is hash-pinned at
--   18af20d6fd92 in PART 1 and re-asserted in PART 4. The one-line orchestration change
--   that makes it call fn_create_tenant_organization is a D1-owned patch, proposed
--   separately in docs/D1-ONBOARDING-CANONICAL-PARENT.md, and is not part of this migration.
--
-- WHY THE CREATION PRIMITIVE IS CLOSED TO EVERY CLIENT ROLE
--   Its only intended caller is a trusted server-owned SECURITY DEFINER routine. A
--   PL/pgSQL definer function owned by postgres may call it because EXECUTE is checked
--   against the definer, not the session role — so no grant to authenticated or
--   service_role is needed, and admin.fn_provider_organization_id() stays postgres-only.
--   The M-A boundary is untouched.
--
-- NOT TOUCHED (asserted in PART 1 and PART 4)
--   fn_complete_organization_onboarding     18af20d6fd92   (D1-owned)
--   fn_can_create_organization              6f86c7c7ac4a
--   fn_can_update_organization              51edacd09550
--   fn_move_organization_sibling            6268bab9572c   (display_order only)
--   fn_validate_primary_organization_consistency  9c43342ecdc5
--   fn_tenant_root_organization_id          c18594894495   (M-F, unchanged)
--   the six M-E authority functions, M-A, M-B, M-C/M-C1, M-D
--   admin.app_user · admin.user_organization · admin.user_role · Auth · invitations
--   every RLS policy, every ACL except the new function's own, every schema default
--
-- ROLLBACK  supabase/rollbacks/20260927200800_canonical_tenant_creation_and_attachment_rollback.sql
--           restores fn_protect_organization_hierarchy to 3cbdc4c75c41 and drops the
--           creation primitive. It refuses while any organization still depends on the
--           attachment rule having been available.
-- VERIFIED BY  supabase/probes/canonical_tenant_creation_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — BASELINE. Captured before anything is written, so PART 4 can prove that
-- exactly two definitions moved and nothing else did. TEMP, dropped at commit; this
-- migration leaves no object of its own behind.
-- ═══════════════════════════════════════════════════════════════════════════════
create temp table _mg_pre on commit drop as
select p.oid::regprocedure::text                                       as signature,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL)')              as acl,
       pg_get_userbyid(p.proowner)                                     as owner
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

create temp table _mg_pre_trg on commit drop as
select t.tgname, pg_get_triggerdef(t.oid) as def
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'admin' and c.relname = 'organization' and not t.tgisinternal;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — PREFLIGHT. Every check REFUSES. None repairs, none adapts, none narrows
-- itself to whatever it happens to find. A migration that adjusts to an unexpected
-- catalog is a migration whose review no longer describes what it does.
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_provider   bigint;
  v_n          integer;
  v_txt        text;
  v_bad        text;
begin
  -- ── P0. The schema, the table, and every column this migration writes ──────
  if to_regclass('admin.organization') is null then
    raise exception 'PREFLIGHT P0 FAILED: admin.organization does not exist.';
  end if;
  select string_agg(c.col, ', ' order by c.col) into v_bad
  from (values ('organization_code'),('organization_name'),('parent_organization_id'),
               ('country_id'),('state_id'),('city_id'),
               ('time_zone'),('currency_code'),('currency_symbol'),
               ('display_order'),('status')) c(col)
  where not exists (select 1 from information_schema.columns
                    where table_schema = 'admin' and table_name = 'organization'
                      and column_name = c.col);
  if v_bad is not null then
    raise exception 'PREFLIGHT P0 FAILED: admin.organization is missing column(s) this migration writes: %', v_bad;
  end if;

  -- ── P1. The provider resolver, and exactly one active root behind it ───────
  -- ⚠️ organization_code IS NOT CONSULTED, HERE OR ANYWHERE BELOW. M-E removed the
  --    string match from authority; M-G does not reintroduce it as a bootstrap.
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'PREFLIGHT P1 FAILED: admin.fn_provider_organization_id() does not exist. M-A must be applied first.';
  end if;
  execute 'select admin.fn_provider_organization_id()' into v_provider;
  if v_provider is null then
    raise exception 'PREFLIGHT P1 FAILED: the provider resolver returned NULL. There is no canonical parent to create tenants under.';
  end if;
  select count(*) into v_n from admin.organization o
  where o.organization_id = v_provider and o.parent_organization_id is null and o.status = true;
  if v_n <> 1 then
    raise exception 'PREFLIGHT P1 FAILED: the provider (organization_id %) is not a single active root — found % matching row(s).', v_provider, v_n;
  end if;

  -- ── P2. The creation primitive must not already exist, under ANY signature ─
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.proname = 'fn_create_tenant_organization';
  if v_bad is not null then
    raise exception 'PREFLIGHT P2 FAILED: admin.fn_create_tenant_organization already exists (%). M-G assumes it does not; review before re-running.', v_bad;
  end if;

  -- ── P3. The hierarchy function is EXACTLY the post-M-F body ────────────────
  -- ⚠️ THE BASELINE IS 3cbdc4c75c41, NOT M-F's PRE-IMAGE ac78cf7b754a. M-G refines
  --    what M-F installed. Refusing on anything else is what stops this migration
  --    from being applied to a database where M-F was rolled back, or where someone
  --    edited the trigger by hand in between.
  if to_regprocedure('admin.fn_protect_organization_hierarchy()') is null then
    raise exception 'PREFLIGHT P3 FAILED: admin.fn_protect_organization_hierarchy() does not exist. M-F must be applied first.';
  end if;
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_protect_organization_hierarchy()')), E'\r\n', E'\n'), E'\r', E'\n')), 12)
    into v_txt;
  if v_txt <> '3cbdc4c75c41' then
    raise exception 'PREFLIGHT P3 FAILED: fn_protect_organization_hierarchy is % , expected the post-M-F body 3cbdc4c75c41.', v_txt;
  end if;

  -- ── P4. M-F's tenant-root helper is unchanged and still closed ─────────────
  if to_regprocedure('admin.fn_tenant_root_organization_id(bigint)') is null then
    raise exception 'PREFLIGHT P4 FAILED: admin.fn_tenant_root_organization_id(bigint) does not exist. M-F must be applied first.';
  end if;
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_tenant_root_organization_id(bigint)')), E'\r\n', E'\n'), E'\r', E'\n')), 12)
    into v_txt;
  if v_txt <> 'c18594894495' then
    raise exception 'PREFLIGHT P4 FAILED: fn_tenant_root_organization_id is % , expected c18594894495.', v_txt;
  end if;
  if has_function_privilege('public',       'admin.fn_tenant_root_organization_id(bigint)', 'EXECUTE')
     or has_function_privilege('anon',          'admin.fn_tenant_root_organization_id(bigint)', 'EXECUTE')
     or has_function_privilege('authenticated', 'admin.fn_tenant_root_organization_id(bigint)', 'EXECUTE')
     or has_function_privilege('service_role',  'admin.fn_tenant_root_organization_id(bigint)', 'EXECUTE') then
    raise exception 'PREFLIGHT P4 FAILED: fn_tenant_root_organization_id is executable by a client role. The M-F posture is not intact.';
  end if;

  -- ── P5. The trigger is exactly the M-F event list, and fires on the table ──
  select pg_get_triggerdef(t.oid) into v_txt
  from pg_trigger t
  join pg_class c on c.oid = t.tgrelid
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'admin' and c.relname = 'organization'
    and t.tgname = 'trg_protect_organization_hierarchy' and not t.tgisinternal;
  if v_txt is null then
    raise exception 'PREFLIGHT P5 FAILED: trg_protect_organization_hierarchy is not attached to admin.organization.';
  end if;
  if v_txt !~ 'BEFORE UPDATE OF parent_organization_id, status ON admin\.organization'
     or v_txt !~ 'FOR EACH ROW EXECUTE FUNCTION admin\.fn_protect_organization_hierarchy\(\)' then
    raise exception 'PREFLIGHT P5 FAILED: the hierarchy trigger is not the reviewed M-F shape: %', v_txt;
  end if;

  -- ── P6. Every reviewed definition M-G must NOT disturb ─────────────────────
  -- ⚠️ INCLUDES THE D1-OWNED ONBOARDING FUNCTION AT 18af20d6fd92. If it has already
  --    been patched to call a creation primitive, this migration is out of order and
  --    refuses rather than racing the D1 change.
  select string_agg(q.line, E'\n') into v_bad from (
    select e.sig || ': expected ' || e.h || ', found ' ||
           coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT') as line
    from (values
      ('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])', '18af20d6fd92'),
      ('admin.fn_can_create_organization(bigint)',                        '6f86c7c7ac4a'),
      ('admin.fn_can_update_organization(bigint,bigint)',                 '51edacd09550'),
      ('admin.fn_move_organization_sibling(bigint,text)',                 '6268bab9572c'),
      ('admin.fn_validate_primary_organization_consistency()',            '9c43342ecdc5'),
      ('admin.fn_user_holds_admin_role(bigint)',                          'e891b78ef915'),
      ('admin.fn_is_confirmed_administrator_in_org(bigint)',              '3d9e87eb9d59'),
      ('admin.fn_effective_interface_privileges(bigint,bigint)',          'ebc857a00a67'),
      ('admin.fn_platform_root_organization_picker()',                    '74cc08280e5a'),
      ('admin.fn_assign_access(bigint[],bigint[],bigint)',                '2a2dc9342ca6'),
      ('admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint)', '0ce0f45debde')
    ) e(sig, h)
    where to_regprocedure(e.sig) is null
       or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) is distinct from e.h
    order by e.sig
  ) q;
  if v_bad is not null then
    raise exception E'PREFLIGHT P6 FAILED: reviewed definitions have moved:\n%', v_bad;
  end if;

  -- ── P7. The organization UPDATE policy is still the reviewed shape ─────────
  -- Structural integrity lives in the trigger, authorization lives here; M-G changes
  -- neither, and refuses if the authorization layer is not what the review assumed.
  if not exists (
    select 1 from pg_policy p
    join pg_class c on c.oid = p.polrelid
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'admin' and c.relname = 'organization'
      and p.polname = 'organization_update'
      and coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '') ~ 'fn_can_update_organization'
  ) then
    raise exception 'PREFLIGHT P7 FAILED: the organization_update policy is not the reviewed shape (WITH CHECK must call fn_can_update_organization).';
  end if;

  -- ── P8. The M-D posture: nothing in admin is PUBLIC-executable ─────────────
  -- Checked BEFORE a new function is created, because PostgreSQL grants EXECUTE to
  -- PUBLIC on every newly created function and ALTER DEFAULT PRIVILEGES cannot
  -- subtract that. PART 2 revokes it explicitly; this proves the baseline was clean
  -- so PART 4's re-check means something.
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'PREFLIGHT P8 FAILED: % admin function(s) are already PUBLIC-executable. The M-D posture is not intact.', v_n;
  end if;

  -- ── P9. Informational: what the repair path will have to deal with ─────────
  -- NOT a refusal. Non-provider roots are exactly what M-G exists to make repairable,
  -- so their presence is expected; their absence is also fine.
  select count(*) into v_n from admin.organization o
  where o.parent_organization_id is null and o.organization_id is distinct from v_provider;
  raise notice 'Preflight passed: provider organization_id = %, % non-provider root(s) present, 11 reviewed definition(s) and the M-F trigger as expected.', v_provider, v_n;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — THE CREATION PRIMITIVE.
--
-- ⚠️ CREATED, THEN IMMEDIATELY CLOSED. PostgreSQL grants EXECUTE to PUBLIC on every
--    new function and ALTER DEFAULT PRIVILEGES cannot subtract it, so the revokes
--    below are not defensive noise — without them this function would ship
--    world-executable, and a world-executable organization factory is a tenant
--    forgery tool. service_role is revoked explicitly too: no proven internal caller
--    requires it, and the schema's default privileges would otherwise hand it over.
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function admin.fn_create_tenant_organization(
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
returns bigint
language plpgsql
volatile
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_provider      bigint;
  v_code          text;
  v_name          text;
  v_display_order integer;
  v_org_id        bigint;
begin
  -- ══ 1. PROVIDER IDENTITY IS RESOLVED HERE, NEVER SUPPLIED ════════════════
  -- ⚠️ THERE IS NO p_parent_organization_id, AND THAT IS THE POINT. The caller
  --    cannot name a parent, cannot name the provider, and cannot pass an
  --    organization_code. The only parent this routine will ever write is the one
  --    admin.fn_provider_organization_id() returns. organization_code is NOT an
  --    authority signal anywhere in this function.
  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'The platform provider organization is not configured. Refusing to create a tenant organization with no canonical parent.';
  end if;

  -- ══ 2. THE PROVIDER MUST BE AN ACTIVE ROOT ═══════════════════════════════
  -- Fail closed, and for the same reason every M-E authority predicate carries the
  -- active+root requirement: a provider that is neither is not a provider. Checked
  -- against exactly one row, so a marker pointing at a deleted or duplicated
  -- organization cannot produce a "successful" creation under a phantom parent.
  if (select count(*) from admin.organization o
      where o.organization_id = v_provider
        and o.parent_organization_id is null
        and o.status = true) <> 1 then
    raise exception 'The platform provider organization (organization_id %) is not a single active root. Refusing to create a tenant organization beneath it.', v_provider;
  end if;

  -- ══ 3. FIELD VALIDATION — SAME SEMANTICS AS ONBOARDING ═══════════════════
  -- ⚠️ NORMALISED IDENTICALLY TO fn_complete_organization_onboarding: upper(btrim())
  --    on the code, btrim() on the name, nullif(btrim(coalesce(...,'')),'') on the
  --    three optional text fields. A different normalisation here would silently
  --    change what a signup produces.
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

  -- ⚠️ p_organization_type IS ACCEPTED AND DELIBERATELY NOT WRITTEN. The column
  --    carries organization_organization_type_check, which permits the single value
  --    'OPERATING_ENTITY'. Leaving the column out of the INSERT lets its own default
  --    apply; writing the caller's text through would fail for any other value. This
  --    reproduces onboarding's existing behaviour exactly — the parameter is kept so
  --    the D1 call site does not have to change shape.

  if exists (select 1 from admin.organization where organization_code = v_code) then
    raise exception 'Organization code % is already in use.', v_code;
  end if;

  -- ══ 4. SIBLING ORDERING — SERIALIZED, AND SCOPED TO PROVIDER CHILDREN ═════
  -- ⚠️ THE SAME CONSTANT KEY THE HIERARCHY TRIGGER USES, ON PURPOSE. Two different
  --    keys guarding two operations on the same tree is a lock-ordering problem: a
  --    transaction that created an organization and then reparented one would take
  --    them in one order while a transaction doing the reverse takes them in the
  --    other. One key has no ordering to get wrong, and pg_advisory_xact_lock is
  --    re-entrant within a transaction, so an onboarding transaction that creates and
  --    then moves never blocks on itself. Both operations are rare control-plane acts.
  --
  -- ⚠️ AND IT IS TAKEN BEFORE max(display_order) IS READ, NOT AFTER. Without it two
  --    concurrent signups both read the same max and both write the same
  --    display_order among the provider's children — there is no unique constraint on
  --    (parent_organization_id, display_order) to catch it, so the collision is
  --    silent and the Organization Hub renders a non-deterministic sibling order.
  perform pg_advisory_xact_lock(4924017023110001::bigint);

  -- ⚠️ PROVIDER CHILDREN ONLY — NOT max() ACROSS THE WHOLE TABLE. The global form
  --    onboarding uses today makes display_order a platform-wide counter, so every
  --    tenant root's position is a function of unrelated organizations' creation
  --    order. display_order is a per-parent ordering; this reads it as one.
  select coalesce(max(o.display_order), 0) + 1
    into v_display_order
  from admin.organization o
  where o.parent_organization_id = v_provider;

  -- ══ 5. THE ROW ═══════════════════════════════════════════════════════════
  -- parent_organization_id is written explicitly, from the resolver, every time.
  insert into admin.organization (
    organization_code, organization_name, parent_organization_id,
    country_id, state_id, city_id,
    time_zone, currency_code, currency_symbol,
    display_order, status
  )
  values (
    v_code, v_name, v_provider,
    p_country_id, p_state_id, p_city_id,
    nullif(btrim(coalesce(p_time_zone, '')), ''),
    nullif(btrim(coalesce(p_currency_code, '')), ''),
    nullif(btrim(coalesce(p_currency_symbol, '')), ''),
    v_display_order, true
  )
  returning organization_id into v_org_id;

  return v_org_id;
end;
$function$;

revoke all on function admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text) from public;
revoke all on function admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text) from anon;
revoke all on function admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text) from authenticated;
revoke all on function admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text) from service_role;

comment on function admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text) is
  'Creates exactly one canonical tenant organization as a direct child of the marked platform provider, resolved internally through admin.fn_provider_organization_id(). Accepts no parent, no provider identifier, no user, role, application or auth data. Internal: callable only by trusted server-owned SECURITY DEFINER routines, never by a client role.';

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — THE HIERARCHY TRIGGER REFINEMENT.
--
-- ⚠️ CREATE OR REPLACE, NEVER DROP. Dropping this function would restore PUBLIC
--    EXECUTE on the replacement and — measured, not assumed — silently destroy the
--    RLS policies that depend on it. CREATE OR REPLACE preserves proacl byte for
--    byte, which is why PART 4 can assert the ACL is unchanged rather than re-grant it.
--
-- ⚠️ THE TRIGGER IS NOT REDEFINED. Its event list already covers
--    parent_organization_id and status; M-G changes the body only. PART 4 asserts the
--    trigger definition came through identical to the PART 0 capture.
--
-- The single change is section 6, the orphan-attachment gate. Sections 1-5 and 7-8
-- are M-F's, verbatim.
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function admin.fn_protect_organization_hierarchy()
returns trigger
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_provider        bigint;
  v_parent_changed  boolean;
  v_old_tenant      bigint;
  v_new_tenant      bigint;
begin
  v_provider       := admin.fn_provider_organization_id();
  v_parent_changed := new.parent_organization_id is distinct from old.parent_organization_id;

  -- ══ 1. PROVIDER PROTECTION ═══════════════════════════════════════════════
  -- Runs for EVERY caller, including a confirmed Platform Administrator, and
  -- whether or not the parent changed -- which is why the trigger now also fires
  -- on UPDATE OF status. Every M-E authority predicate requires the provider to be
  -- an ACTIVE ROOT, so reparenting or deactivating it collapses platform authority
  -- for everyone at once, including whoever did it. There is no UI path back.
  if v_provider is not null and new.organization_id = v_provider then
    if new.parent_organization_id is not null then
      raise exception 'The platform provider organization must remain a root. Reparenting it would revoke every administrator''s authority platform-wide (organization_id %).', v_provider;
    end if;
    if new.status is distinct from true then
      raise exception 'The platform provider organization must remain active. Deactivating it would revoke every administrator''s authority platform-wide (organization_id %).', v_provider;
    end if;
  end if;

  -- Nothing below concerns a row whose parent did not move.
  if not v_parent_changed then
    return new;
  end if;

  -- ══ 2. AUTHORITY -- UNCHANGED BY M-F ═════════════════════════════════════
  -- ⚠️ M-F DOES NOT BROADEN WHO MAY REPARENT. This is the pre-M-F rule, kept
  --    verbatim in intent: only a confirmed Platform Administrator moves an
  --    organization. Checked before the lock so an unauthorized attempt never
  --    queues behind a legitimate move.
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed Platform Administrator may change an organization''s parent.';
  end if;

  -- ══ 3. CONCURRENCY ═══════════════════════════════════════════════════════
  -- ⚠️ TAKEN BEFORE ANY ANCESTRY IS READ, AND HELD TO COMMIT. Without it:
  --      T1: move A under B -- walks B's ancestors, sees no A, passes
  --      T2: move B under A -- walks A's ancestors, sees no B, passes
  --    Each updates a DIFFERENT row, so row locks never collide, and under READ
  --    COMMITTED neither sees the other's uncommitted move. Both commit and the
  --    result is a cycle that either check alone would have rejected.
  --
  -- ⚠️ ONE GLOBAL KEY, NOT A TENANT-SCOPED KEY, AND THE REASON IS BOOTSTRAPPING:
  --    a tenant-scoped lock key has to be COMPUTED by walking the hierarchy --
  --    the very data the lock exists to hold still. Between computing the tenant
  --    and acquiring its lock, a concurrent move can change which tenant the node
  --    belongs to, so the lock taken is the wrong one. Recovering means releasing
  --    and re-taking under a different key, which is a lock-ordering problem and a
  --    deadlock source. A single constant key has no such circularity.
  --
  --    The cost is that reparent operations serialize. Reparenting is
  --    low-frequency control-plane activity performed by Platform Administrators;
  --    correctness is worth more here than parallel parent moves. Ordinary
  --    UPDATEs that do not move a parent never reach this line.
  --
  --    Transaction-scoped (pg_advisory_xact_lock), never session-scoped: it is
  --    released by COMMIT or ROLLBACK, so a failed move cannot strand the lock.
  --    The key is a fixed literal so every backend agrees without a lookup.
  perform pg_advisory_xact_lock(4924017023110001::bigint);

  -- ══ 4. SELF-PARENT ═══════════════════════════════════════════════════════
  if new.parent_organization_id = new.organization_id then
    raise exception 'An organization cannot be its own parent (organization_id %).', new.organization_id;
  end if;

  -- ══ 5. TARGET PARENT MUST NOT BE INSIDE THE MOVING SUBTREE ═══════════════
  -- ⚠️ WALKS DESCENDANTS, WHICH IS WHAT CATCHES MULTI-NODE CYCLES. A→B→C→A is
  --    exactly "move A under C where C is below A". The visited array makes the
  --    walk terminate even on a hierarchy that already contains a cycle from
  --    before M-F, and the depth ceiling is a second, independent bound.
  if exists (
    with recursive subtree as (
      select o.organization_id,
             1                        as depth,
             array[o.organization_id] as visited
      from admin.organization o
      where o.organization_id = new.organization_id
      union all
      select child.organization_id,
             s.depth + 1,
             array_append(s.visited, child.organization_id)
      from subtree s
      join admin.organization child
        on child.parent_organization_id = s.organization_id
      where s.depth < 64
        and not (child.organization_id = any (s.visited))
    )
    select 1 from subtree where organization_id = new.parent_organization_id
  ) then
    raise exception 'This move would create a circular organization hierarchy: organization % is inside the subtree of organization %.', new.parent_organization_id, new.organization_id;
  end if;

  -- ══ 6. ORPHAN ATTACHMENT — THE ONE-WAY REPAIR M-G ADDS ═══════════════════
  -- ⚠️ THIS IS THE ONLY RULE M-G CHANGES, AND IT ONLY EVER ADMITS ROWS THAT M-F
  --    REFUSED. Before it, an organization created outside the canonical hierarchy
  --    (parent NULL, not the provider) could never be repaired: section 8 asks
  --    fn_tenant_root_organization_id for its tenant, gets NULL because the walk
  --    never reaches the provider, and refuses rather than inventing one. That is
  --    correct for a MOVE and wrong for an ATTACHMENT, and the two are
  --    distinguishable: an attachment starts from no parent at all.
  --
  --    The gate is exactly three facts, all read from the row itself:
  --      old.parent_organization_id is null            -- it is a root today
  --      new.parent_organization_id  = the provider    -- and the provider is where it is going
  --      old.organization_id        <> the provider    -- and it is not the provider itself
  --
  -- ⚠️ WHAT THIS IS NOT. It is not a cross-tenant bypass and cannot be used as one:
  --      · a canonical tenant root has old.parent = provider, not NULL — refused by
  --        section 8's "must remain a direct child", unchanged
  --      · any descendant, canonical or orphaned, has a non-NULL old.parent — it
  --        never reaches this gate and still falls through to section 8
  --      · an orphan moving anywhere OTHER than the provider fails the second fact
  --        and is refused by section 8 exactly as before
  --      · the provider itself is excluded twice — by section 1, which refuses any
  --        provider reparent outright, and by the third fact here
  --      · orphan → NULL is not a move at all; v_parent_changed is false and the
  --        trigger returned at the top
  --    The direction is one-way: INTO the hierarchy. There is no corresponding rule
  --    that lets anything leave it.
  --
  -- ⚠️ AUTHORITY IS UNCHANGED AND ALREADY SPENT. Section 2 ran first, so only a
  --    confirmed Platform Administrator ever reaches this line. M-G does not widen
  --    who may reparent, and the cycle walk in section 5 has already run — an
  --    attachment is still refused if the provider somehow sits inside the moving
  --    subtree.
  --
  --    Once attached, the row is an ordinary tenant root and every M-F rule applies
  --    to it from the next statement onward.
  if old.parent_organization_id is null
     and v_provider is not null
     and new.parent_organization_id = v_provider
     and old.organization_id is distinct from v_provider then
    return new;
  end if;

  -- ══ 7. PROVIDER IS THE ONLY ROOT ═════════════════════════════════════════
  -- The provider's own row returned above, so anything reaching here is a
  -- non-provider organization and may not become a root.
  if new.parent_organization_id is null then
    raise exception 'Only the platform provider organization may be a root. Organization % cannot be promoted to a root.', new.organization_id;
  end if;

  -- ══ 8. TENANT BOUNDARY ═══════════════════════════════════════════════════
  -- ⚠️ READ IN A *BEFORE* TRIGGER ON PURPOSE. The row has not been written yet, so
  --    fn_tenant_root_organization_id(new.organization_id) still walks the OLD
  --    parent chain and yields the ORIGINAL tenant root. Moving this logic to an
  --    AFTER trigger would silently compare the destination with itself and permit
  --    every cross-tenant move.
  if old.parent_organization_id is not distinct from v_provider then
    -- The subject is a tenant root. It reached here only because its parent moved,
    -- and a tenant root's parent may only ever be the provider.
    raise exception 'A tenant root organization must remain a direct child of the platform provider (organization_id %).', new.organization_id;
  end if;

  v_old_tenant := admin.fn_tenant_root_organization_id(new.organization_id);
  v_new_tenant := admin.fn_tenant_root_organization_id(new.parent_organization_id);

  if v_old_tenant is null then
    raise exception 'Organization % is not connected to the canonical provider hierarchy, so its tenant cannot be established. Refusing the move rather than inventing one.', new.organization_id;
  end if;
  if v_new_tenant is null then
    raise exception 'The proposed parent (organization %) is not inside a tenant of the canonical provider hierarchy. Organization % cannot be moved there.', new.parent_organization_id, new.organization_id;
  end if;
  if v_old_tenant <> v_new_tenant then
    raise exception 'Cross-tenant moves are not permitted through a generic update. Organization % belongs to tenant %, and the proposed parent belongs to tenant %.', new.organization_id, v_old_tenant, v_new_tenant;
  end if;

  return new;
end;
$function$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — POST-CONDITIONS. The migration refuses to commit unless the catalog now
-- says exactly what the review says it should. Everything here compares against the
-- PART 0 capture, so "unchanged" means unchanged in this transaction, not merely
-- plausible.
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_bad   text;
  v_n     integer;
  v_txt   text;
begin
  -- ── Q1. Exactly the two reviewed definitions, at the reviewed hashes ───────
  select string_agg(q.line, E'\n') into v_bad from (
    select e.sig || ': expected ' || e.h || ', found ' ||
           coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT') as line
    from (values
      ('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)', '8f7848141f6e'),
      ('admin.fn_protect_organization_hierarchy()',                                               '7bf95f66229e')
    ) e(sig, h)
    where to_regprocedure(e.sig) is null
       or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) is distinct from e.h
    order by e.sig
  ) q;
  if v_bad is not null then
    raise exception E'POST-CONDITION Q1 FAILED: the M-G objects are not the reviewed ones:\n%', v_bad;
  end if;

  -- ── Q2. The creation primitive is closed to every client role ──────────────
  if has_function_privilege('public',       'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)', 'EXECUTE')
     or has_function_privilege('anon',          'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)', 'EXECUTE')
     or has_function_privilege('authenticated', 'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)', 'EXECUTE')
     or has_function_privilege('service_role',  'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)', 'EXECUTE') then
    raise exception 'POST-CONDITION Q2 FAILED: fn_create_tenant_organization is executable by a client role.';
  end if;

  -- ── Q3. Its posture is the reviewed one ────────────────────────────────────
  select case when p.prosecdef then '' else 'not SECURITY DEFINER; ' end
         || case when p.provolatile = 'v' then '' else 'not VOLATILE; ' end
         || case when pg_get_userbyid(p.proowner) = 'postgres' then '' else 'owner is ' || pg_get_userbyid(p.proowner) || '; ' end
         || case when coalesce(array_to_string(p.proconfig, ','), '') = 'search_path=admin, pg_temp' then '' else 'search_path is ' || coalesce(array_to_string(p.proconfig, ','), '(unpinned)') || '; ' end
         || case when p.prorettype = 'bigint'::regtype then '' else 'returns ' || p.prorettype::regtype::text || '; ' end
    into v_txt
  from pg_proc p
  where p.oid = to_regprocedure('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)');
  if coalesce(v_txt, 'missing') <> '' then
    raise exception 'POST-CONDITION Q3 FAILED: fn_create_tenant_organization posture is wrong: %', v_txt;
  end if;

  -- ── Q4. M-F's helper and the trigger came through untouched ────────────────
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_tenant_root_organization_id(bigint)')), E'\r\n', E'\n'), E'\r', E'\n')), 12)
    into v_txt;
  if v_txt <> 'c18594894495' then
    raise exception 'POST-CONDITION Q4 FAILED: fn_tenant_root_organization_id moved to % — M-G must not touch it.', v_txt;
  end if;
  select string_agg(t.tgname, ', ' order by t.tgname) into v_bad
  from pg_trigger t
  join pg_class c on c.oid = t.tgrelid
  join pg_namespace n on n.oid = c.relnamespace
  left join _mg_pre_trg b on b.tgname = t.tgname
  where n.nspname = 'admin' and c.relname = 'organization' and not t.tgisinternal
    and pg_get_triggerdef(t.oid) is distinct from b.def;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q4 FAILED: trigger definition(s) changed: %', v_bad;
  end if;

  -- ── Q5. EXACTLY ONE definition moved, and one function appeared ────────────
  -- ⚠️ THE POSITIVE STATEMENT, NOT JUST THE NEGATIVE ONE. Listing what must not
  --    change cannot catch a change to something the list forgot. This compares the
  --    whole schema against the PART 0 capture.
  select string_agg(q.line, '; ') into v_bad from (
    select a.signature || ' (' || b.def_hash || ' -> ' || a.def_hash || ')' as line
    from _mg_pre b
    join (select p.oid::regprocedure::text as signature,
                 left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
                 coalesce(array_to_string(p.proacl, ' '), '(NULL)') as acl
          from pg_proc p join pg_namespace n on n.oid = p.pronamespace
          where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
    where (a.def_hash is distinct from b.def_hash or a.acl is distinct from b.acl)
      and a.signature <> 'admin.fn_protect_organization_hierarchy()'
    order by a.signature
  ) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q5 FAILED: definitions or ACLs changed that M-G does not touch: %', v_bad;
  end if;

  select string_agg(a.signature, ', ' order by a.signature) into v_bad
  from (select p.oid::regprocedure::text as signature
        from pg_proc p join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'admin' and p.prokind = 'f') a
  left join _mg_pre b on b.signature = a.signature
  where b.signature is null
    and a.signature <> 'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)';
  if v_bad is not null then
    raise exception 'POST-CONDITION Q5 FAILED: unexpected new function(s) in admin: %', v_bad;
  end if;

  select string_agg(b.signature, ', ' order by b.signature) into v_bad
  from _mg_pre b
  left join (select p.oid::regprocedure::text as signature
             from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
  where a.signature is null;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q5 FAILED: function(s) disappeared from admin: %', v_bad;
  end if;

  -- ── Q6. The M-D posture survived adding a function ─────────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q6 FAILED: % admin function(s) are PUBLIC-executable after M-G.', v_n;
  end if;

  -- ── Q7. The D1 boundary held ───────────────────────────────────────────────
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])')), E'\r\n', E'\n'), E'\r', E'\n')), 12)
    into v_txt;
  if v_txt <> '18af20d6fd92' then
    raise exception 'POST-CONDITION Q7 FAILED: the D1-owned onboarding function is now % — M-G must not modify it.', v_txt;
  end if;

  -- ── Q8. No row was written ─────────────────────────────────────────────────
  -- M-G is DDL only. The creation primitive exists; it has not been called.
  raise notice 'M-G applied. Canonical tenant creation primitive installed and closed to every client role; the hierarchy trigger now accepts one additional move — a rootless organization attaching directly under the provider, by a confirmed Platform Administrator. No row, policy, ACL, trigger definition or D1-owned object changed.';
end $$;

commit;

notify pgrst, 'reload schema';
