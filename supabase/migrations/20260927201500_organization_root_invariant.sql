-- ═══════════════════════════════════════════════════════════════════════════════
-- OH-4 — CANONICAL ORGANIZATION ROOT CLOSURE                      20260927201500
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- THE INVARIANT THIS CLOSES
--   Only admin.fn_provider_organization_id() may have parent_organization_id IS NULL.
--   Every other row in admin.organization must have a non-null parent.
--
-- WHAT THIS MIGRATION CREATES — and it is one trigger and one function, nothing else
--   admin.fn_enforce_organization_root_invariant()   new, trigger-only
--   trg_enforce_organization_root_invariant          new, BEFORE INSERT ON admin.organization
--
-- ⚠️ A SEPARATE INSERT TRIGGER, NOT AN EXTENSION OF THE HIERARCHY TRIGGER. The obvious
--    move is to widen trg_protect_organization_hierarchy from
--    `BEFORE UPDATE OF parent_organization_id, status` to `BEFORE INSERT OR UPDATE OF …`,
--    which PostgreSQL permits. It was rejected, and the reason is regression surface, not
--    taste: admin.fn_protect_organization_hierarchy reads `old.` in seven places — the
--    parent-changed test, the orphan-attachment gate, the tenant-root test — and `old` is
--    NULL on INSERT. Making it INSERT-aware means a tg_op branch through the whole body,
--    a new hash, and a new review of a function that M-F, M-G, M-H, OH-1 and OH-2 all pin
--    at 7bf95f66229e. A second trigger with a twelve-line body changes that function not
--    at all; PART 3 asserts its hash, ACL and trigger definition are byte-identical after
--    this migration. Two triggers on one table, each with one job, is also simply easier
--    to read than one trigger with two.
--
-- ⚠️ PROVIDER IDENTITY COMES FROM admin.fn_provider_organization_id(), NEVER FROM
--    organization_code. M-A exists precisely so that a business-code edit cannot move
--    provider identity, and the string 'DRUTHION_PLATFORM' appears nowhere below.
--
-- ═══════════════════════════════════════════════════════════════════════════════
-- BOOTSTRAP, AND WHY THIS IS NOT A CHICKEN-AND-EGG
-- ═══════════════════════════════════════════════════════════════════════════════
--   The concern is real and was checked rather than assumed. fn_provider_organization_id()
--   reads admin.platform_provider, whose one row was BACKFILLED by M-A
--   (20260927200000 PART 3) from an organization that already existed — created, long
--   before the schema split, by the admin-era bootstrap migrations
--   (20260908220000, 20260908230000, 20260909010000, 20260909020000). None of those
--   writes admin.organization; they are historical and unreachable. So on this
--   installation there is NO live function that creates the provider organization, and
--   M-A's own preflight refuses to run unless one is already there.
--
--   That means the guard below cannot break the supported installation path, because on
--   this installation that path has already run. It would, however, make a FUTURE clean
--   install impossible — the first root could never be written — so the function carries
--   one narrow bootstrap branch:
--
--       a NULL-parent INSERT is admitted only while admin.platform_provider designates
--       no provider AND admin.organization holds no root at all.
--
--   Exactly one row can ever pass it, and only into an empty, provider-less platform —
--   which is a platform where every M-E authority predicate already denies everything,
--   so the branch grants nothing that was not already unreachable. The moment a provider
--   is designated it is dead code. PART 1 proves it is dead code HERE (P1 asserts one
--   provider row), and the verify probe asserts the same thing live, so if it ever stops
--   being dead someone finds out from a probe rather than from an incident.
--
-- ═══════════════════════════════════════════════════════════════════════════════
-- WHAT THIS MIGRATION DELIBERATELY DOES NOT DO
-- ═══════════════════════════════════════════════════════════════════════════════
-- ⚠️ IT DOES NOT REQUIRE PLATFORM-ADMINISTRATOR AUTHORITY FOR A DIRECT CHILD OF THE
--    PROVIDER, AND THAT IS A MEASURED DECISION, NOT AN OVERSIGHT. A direct child of the
--    provider is a tenant root, and the obvious symmetry with the UPDATE trigger's
--    "only a confirmed Platform Administrator may change a parent" would be to demand the
--    same on INSERT. It would break self-service signup outright:
--    admin.fn_complete_organization_onboarding calls admin.fn_create_tenant_organization
--    on behalf of a user who has just registered and is, by definition, NOT a Platform
--    Administrator. That is the designed tenant-root path (D1-1, 20260927200900), so a
--    rule forbidding it would be a rule against the product.
--
--    Nor does this migration invent a session flag, a GUC or a "created by the canonical
--    function" marker to tell the two apart. Those make the guard a suggestion — anything
--    that can set the flag can bypass the rule — and the brief is right that they should
--    not be reached for casually.
--
--    What remains open is therefore narrow and is reported rather than papered over: a
--    client role that satisfies the organization_insert policy could POST a row with
--    parent = provider and create a tenant root without passing through
--    fn_provider_create_organization's Platform-Administrator check. Whether that is
--    reachable depends on admin.fn_can_create_organization(bigint) — hash 6f86c7c7ac4a,
--    live-only, body not in this repository. supabase/probes/organization_root_invariant_verify.sql
--    captures it (check 17) so the question is answered from the catalogue rather than
--    guessed at here.
--
-- ⚠️ IT DOES NOT TOUCH D1. admin.fn_complete_organization_onboarding already creates its
--    organization through admin.fn_create_tenant_organization, which writes
--    parent_organization_id = provider explicitly — rewired by D1-1 (20260927200900),
--    whose own post-condition Q3 asserts the direct INSERT is gone from that body. There
--    was nothing left to rewire, and this migration references no D1 object.
--
-- ⚠️ IT MUTATES NO DATA. PART 1 proves the live hierarchy already satisfies the invariant
--    and REFUSES if it does not, naming the offending organization_ids. A migration that
--    quietly reparented customer rows to make its own guard installable would be the
--    worst possible version of this change.
--
-- ROLLBACK     supabase/rollbacks/20260927201500_organization_root_invariant_rollback.sql
-- VERIFIED BY  supabase/probes/organization_root_invariant_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — BASELINE. Captured before anything is written, so PART 3 can say
--          "unchanged in this transaction" rather than "plausible".
-- ═══════════════════════════════════════════════════════════════════════════════

create temp table _oh4_fn_before on commit drop as
select p.oid::regprocedure::text                                     as sig,
       left(md5(replace(replace(pg_get_functiondef(p.oid), chr(13) || chr(10), chr(10)),
                        chr(13), chr(10))), 12)                      as hash_,
       pg_get_userbyid(p.proowner)                                   as owner_,
       coalesce(array_to_string(p.proacl, ' '), '(null)')            as acl
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f'
  and p.proname in ('fn_protect_organization_hierarchy', 'fn_provider_organization_id',
                    'fn_tenant_root_organization_id', 'fn_create_tenant_organization',
                    'fn_provider_create_organization', 'fn_create_descendant_organization',
                    'fn_complete_organization_onboarding', 'fn_move_organization_sibling',
                    'fn_can_create_organization', 'fn_can_update_organization',
                    'fn_authorized_organizations');

create temp table _oh4_trg_before on commit drop as
select t.tgname::text as tgname, pg_get_triggerdef(t.oid) as def
from pg_trigger t
where t.tgrelid = 'admin.organization'::regclass and not t.tgisinternal;

create temp table _oh4_org_before on commit drop as
select (select count(*) from admin.organization)                                       as organizations,
       (select count(*) from admin.organization where parent_organization_id is null)  as roots,
       (select count(*) from admin.platform_provider)                                  as provider_rows,
       (select count(*) from pg_policy where polrelid = 'admin.organization'::regclass) as policies,
       (select count(*) from pg_constraint where conrelid = 'admin.organization'::regclass) as constraints_;


-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — PREFLIGHT, INCLUDING THE LIVE DATA PROOF.
-- ═══════════════════════════════════════════════════════════════════════════════
do $preflight$
declare
  v_provider bigint;
  v_n        integer;
  v_txt      text;
  v_hash     text;
begin
  -- ── P1. Exactly one designated provider, and it is an active root ──────────
  select count(*) into v_n from admin.platform_provider;
  if v_n <> 1 then
    raise exception 'PREFLIGHT P1 FAILED: admin.platform_provider holds % row(s), expected exactly 1. Provider identity must be designated before the root invariant can name an exception to it. Nothing was changed.', v_n;
  end if;

  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'PREFLIGHT P1 FAILED: fn_provider_organization_id() returned NULL despite a platform_provider row. Nothing was changed.';
  end if;

  select count(*) into v_n
  from admin.organization o
  where o.organization_id = v_provider and o.parent_organization_id is null and o.status = true;
  if v_n <> 1 then
    raise exception 'PREFLIGHT P1 FAILED: the designated provider (organization_id %) is not an active root. Nothing was changed.', v_provider;
  end if;

  -- ── P2. ⚠️ THE LIVE DATA PROOF. NO MUTATION, ONLY A REFUSAL. ───────────────
  --    Installing a guard over data that already violates it is how a constraint gets
  --    added WITH a quiet UPDATE that nobody reviewed. If this database holds a
  --    non-provider root, this migration stops and names it. Repairing it is a decision
  --    with an owner — and M-G's orphan-attachment rule is the reviewed way to do it.
  select string_agg(o.organization_id::text || ' (' || o.organization_code || ')', ', ' order by o.organization_id)
    into v_txt
  from admin.organization o
  where o.parent_organization_id is null and o.organization_id <> v_provider;
  if v_txt is not null then
    raise exception 'PREFLIGHT P2 FAILED: % non-provider organization(s) have no parent: %. Attach them to the canonical hierarchy first — admin.fn_protect_organization_hierarchy already admits orphan-root -> provider as a reviewed repair. This migration will not reparent customer data to make its own guard installable. Nothing was changed.',
      (select count(*) from admin.organization where parent_organization_id is null and organization_id <> v_provider), v_txt;
  end if;

  -- ── P3. Every non-null parent actually exists ─────────────────────────────
  --    A dangling parent is not caught by the invariant below, and it makes the tenant
  --    walk return NULL for a whole subtree. The FK should make this impossible; it is
  --    asserted because "should" is not evidence.
  select string_agg(o.organization_id::text, ', ' order by o.organization_id) into v_txt
  from admin.organization o
  where o.parent_organization_id is not null
    and not exists (select 1 from admin.organization p where p.organization_id = o.parent_organization_id);
  if v_txt is not null then
    raise exception 'PREFLIGHT P3 FAILED: organization(s) % reference a parent row that does not exist. Nothing was changed.', v_txt;
  end if;

  -- ── P4. No cycles ─────────────────────────────────────────────────────────
  --    ⚠️ ONE SET-BASED WALK, NOT A CORRELATED ONE PER ROW. Every organization with a
  --       parent walks upward carrying the id it started from; a node that reaches
  --       ITSELF is on a cycle. Bounded twice — the depth ceiling and the `not looped`
  --       predicate — so it terminates on a hierarchy that already loops, which is the
  --       only kind of hierarchy this check exists to find.
  with recursive walk(start_id, id, depth, looped) as (
    select o.organization_id, o.parent_organization_id, 1, false
    from admin.organization o
    where o.parent_organization_id is not null
    union all
    select w.start_id, p.parent_organization_id, w.depth + 1,
           (p.parent_organization_id = w.start_id)
    from walk w
    join admin.organization p on p.organization_id = w.id
    where w.id is not null and w.depth < 64 and not w.looped
  )
  select string_agg(distinct w.start_id::text, ', ') into v_txt from walk w where w.looped;
  if v_txt is not null then
    raise exception 'PREFLIGHT P4 FAILED: organization(s) % sit on a parent cycle. The hierarchy trigger blocks new ones; this is pre-existing data and must be repaired before the root invariant is meaningful. Nothing was changed.', v_txt;
  end if;

  -- ── P5. The hierarchy trigger is the reviewed one, and is UPDATE-only today ─
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_protect_organization_hierarchy()')), chr(13) || chr(10), chr(10)),
                          chr(13), chr(10))), 12) into v_hash;
  if v_hash is distinct from '7bf95f66229e' then
    raise exception 'PREFLIGHT P5 FAILED: fn_protect_organization_hierarchy is % but M-G shipped 7bf95f66229e. This migration is reviewed against that body and leaves it untouched; if it has changed, the review no longer describes this system. Nothing was changed.', coalesce(v_hash, 'ABSENT');
  end if;

  select pg_get_triggerdef(t.oid) into v_txt
  from pg_trigger t
  where t.tgrelid = 'admin.organization'::regclass and t.tgname = 'trg_protect_organization_hierarchy' and not t.tgisinternal;
  if v_txt is null or v_txt !~ 'BEFORE UPDATE OF parent_organization_id, status' then
    raise exception 'PREFLIGHT P5 FAILED: trg_protect_organization_hierarchy is not the reviewed UPDATE-only trigger (found: %). Nothing was changed.', coalesce(v_txt, 'MISSING');
  end if;

  -- ── P6. ⚠️ NOTHING ALREADY GUARDS INSERT, AND THIS WILL NOT ADOPT ONE ──────
  select string_agg(t.tgname, ', ' order by t.tgname) into v_txt
  from pg_trigger t
  where t.tgrelid = 'admin.organization'::regclass and not t.tgisinternal
    and (t.tgtype::int & 4) > 0;
  if v_txt is not null then
    raise exception 'PREFLIGHT P6 FAILED: an INSERT trigger already exists on admin.organization (%). This migration creates the root guard and will not silently replace an object it did not write. Nothing was changed.', v_txt;
  end if;

  -- ── P7. The objects this migration creates must not already exist ─────────
  if to_regprocedure('admin.fn_enforce_organization_root_invariant()') is not null then
    raise exception 'PREFLIGHT P7 FAILED: admin.fn_enforce_organization_root_invariant() already exists. Nothing was changed.';
  end if;

  raise notice 'Preflight passed: provider % is the single active root, % organization(s) all have a parent or are the provider, no dangling parents, no cycles, the hierarchy trigger is 7bf95f66229e and UPDATE-only, and no INSERT trigger exists.',
    v_provider, (select count(*) from admin.organization);
end
$preflight$;


-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — THE GUARD.
-- ═══════════════════════════════════════════════════════════════════════════════

create function admin.fn_enforce_organization_root_invariant()
returns trigger
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_provider bigint;
begin
  -- Everything with a parent is somebody else's problem: the FK proves the parent row
  -- exists, and trg_protect_organization_hierarchy governs every later move of it.
  if new.parent_organization_id is not null then
    return new;
  end if;

  v_provider := admin.fn_provider_organization_id();

  -- ⚠️ ONCE A PROVIDER IS DESIGNATED, NO ROOT INSERT IS EVER LEGITIMATE. The provider's
  --    own row already exists — admin.platform_provider carries a foreign key to it — so
  --    an INSERT claiming to be a root is always a second root, whatever it is called
  --    and whoever writes it. This runs for EVERY writer, including SECURITY DEFINER
  --    routines and roles that bypass RLS, which is the whole reason it is a trigger and
  --    not a policy.
  if v_provider is not null then
    raise exception 'Only the platform provider organization may be a root. Organization "%" was submitted with no parent; every other organization must be created beneath one — a tenant root through admin.fn_provider_create_organization, anything deeper through admin.fn_create_descendant_organization.', new.organization_code
      using errcode = '23514';
  end if;

  -- ── BOOTSTRAP. See the header. ────────────────────────────────────────────
  -- ⚠️ REACHABLE ONLY ON A PLATFORM WITH NO DESIGNATED PROVIDER AND NO ROOT AT ALL,
  --    which is a platform where every authority predicate already denies everything.
  --    It admits exactly one row — the first root of a fresh installation — and is dead
  --    the instant admin.platform_provider is populated. PART 1 proves it is dead here.
  if exists (select 1 from admin.organization o where o.parent_organization_id is null) then
    raise exception 'No platform provider is designated, and a root organization already exists. Designate the provider in admin.platform_provider before creating another root; this installation cannot have two.'
      using errcode = '23514';
  end if;

  return new;
end;
$function$;

comment on function admin.fn_enforce_organization_root_invariant() is
  'BEFORE INSERT guard on admin.organization: only the organization designated in admin.platform_provider (read through admin.fn_provider_organization_id()) may have parent_organization_id IS NULL. Applies to every writer, including SECURITY DEFINER routines and RLS-exempt roles, which is why it is a trigger rather than a policy. Provider identity is never derived from organization_code. One bootstrap branch admits the first root of an installation that has no designated provider and no root; it is unreachable once platform_provider is populated.';

-- ⚠️ TRIGGER-ONLY, SO NO CLIENT ROLE MAY EXECUTE IT. Supabase's default privileges give a
--    newly created function `=X/postgres` — that leading `=X` is PUBLIC — with no GRANT
--    written anywhere. M-D's posture is that no function in admin is PUBLIC-executable;
--    these REVOKEs are what make that true for this one, and PART 3 asserts it.
revoke all on function admin.fn_enforce_organization_root_invariant() from public;
revoke all on function admin.fn_enforce_organization_root_invariant() from anon;
revoke all on function admin.fn_enforce_organization_root_invariant() from authenticated;
revoke all on function admin.fn_enforce_organization_root_invariant() from service_role;

-- ⚠️ BEFORE, NOT AFTER. An AFTER trigger would let the row be written and then raise,
--    which is correct but wasteful, and it would fire after any other BEFORE trigger had
--    already acted on a row that was never going to be legal.
create trigger trg_enforce_organization_root_invariant
  before insert on admin.organization
  for each row
  execute function admin.fn_enforce_organization_root_invariant();

comment on trigger trg_enforce_organization_root_invariant on admin.organization is
  'OH-4: closes the canonical root invariant on INSERT. Separate from trg_protect_organization_hierarchy, which governs UPDATE and is left byte-identical.';


-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — POST-CONDITIONS.
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
declare
  v_txt      text;
  v_n        integer;
  v_provider bigint;
begin
  -- ── Q1. The guard exists, with the reviewed posture ───────────────────────
  select case when p.oid is null then 'ABSENT; '
              else case when p.prosecdef then '' else 'not SECURITY DEFINER; ' end
                || case when p.provolatile = 'v' then '' else 'not VOLATILE; ' end
                || case when pg_get_userbyid(p.proowner) = 'postgres' then '' else 'owner is ' || pg_get_userbyid(p.proowner) || '; ' end
                || case when coalesce(array_to_string(p.proconfig, ','), '') = 'search_path=admin, pg_temp' then '' else 'search_path is ' || coalesce(array_to_string(p.proconfig, ','), '(unpinned)') || '; ' end
                || case when p.prorettype = 'trigger'::regtype then '' else 'returns ' || p.prorettype::regtype::text || '; ' end
         end into v_txt
  from pg_proc p where p.oid = to_regprocedure('admin.fn_enforce_organization_root_invariant()');
  if coalesce(v_txt, 'ABSENT; ') <> '' then
    raise exception 'POST-CONDITION Q1 FAILED: fn_enforce_organization_root_invariant posture is wrong: %', coalesce(v_txt, 'ABSENT');
  end if;

  -- ── Q2. No client role may execute it ─────────────────────────────────────
  if has_function_privilege('public',        'admin.fn_enforce_organization_root_invariant()', 'EXECUTE')
     or has_function_privilege('anon',          'admin.fn_enforce_organization_root_invariant()', 'EXECUTE')
     or has_function_privilege('authenticated', 'admin.fn_enforce_organization_root_invariant()', 'EXECUTE')
     or has_function_privilege('service_role',  'admin.fn_enforce_organization_root_invariant()', 'EXECUTE') then
    raise exception 'POST-CONDITION Q2 FAILED: a client role can execute the root-invariant trigger function.';
  end if;

  -- ── Q3. The trigger is attached, BEFORE INSERT, FOR EACH ROW, enabled ─────
  select pg_get_triggerdef(t.oid) into v_txt
  from pg_trigger t
  where t.tgrelid = 'admin.organization'::regclass and t.tgname = 'trg_enforce_organization_root_invariant';
  if v_txt is null
     or v_txt !~ 'BEFORE INSERT ON admin\.organization'
     or v_txt !~ 'FOR EACH ROW'
     or v_txt !~ 'EXECUTE FUNCTION admin\.fn_enforce_organization_root_invariant\(\)' then
    raise exception 'POST-CONDITION Q3 FAILED: the root-invariant trigger is not the reviewed shape (found: %).', coalesce(v_txt, 'MISSING');
  end if;

  -- ── Q4. ⚠️ THE HIERARCHY TRIGGER IS BYTE-IDENTICAL. This is the claim the
  --        "separate trigger" design was chosen to be able to make.
  select string_agg(b.sig || ' (' || b.hash_ || ' -> ' ||
                    coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                                              chr(13), chr(10))), 12), 'ABSENT') || ')', '; ')
    into v_txt
  from _oh4_fn_before b
  where to_regprocedure(b.sig) is null
     or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                         chr(13), chr(10))), 12) is distinct from b.hash_
     or coalesce((select array_to_string(p.proacl, ' ') from pg_proc p where p.oid = to_regprocedure(b.sig)), '(null)') is distinct from b.acl
     or coalesce((select pg_get_userbyid(p.proowner) from pg_proc p where p.oid = to_regprocedure(b.sig)), '') is distinct from b.owner_;
  if v_txt is not null then
    raise exception 'POST-CONDITION Q4 FAILED: % changed. OH-4 creates one function and one trigger and modifies nothing else.', v_txt;
  end if;

  select string_agg(b.tgname, ', ') into v_txt
  from _oh4_trg_before b
  where pg_get_triggerdef((select t.oid from pg_trigger t
                           where t.tgrelid = 'admin.organization'::regclass and t.tgname = b.tgname)) is distinct from b.def;
  if v_txt is not null then
    raise exception 'POST-CONDITION Q4 FAILED: the definition of pre-existing trigger(s) % changed.', v_txt;
  end if;

  -- ── Q5. Exactly one trigger was added, and it is ours ─────────────────────
  select count(*) into v_n
  from pg_trigger t
  where t.tgrelid = 'admin.organization'::regclass and not t.tgisinternal;
  if v_n <> (select count(*) from _oh4_trg_before) + 1 then
    raise exception 'POST-CONDITION Q5 FAILED: admin.organization now has % non-internal trigger(s); expected exactly one more than before.', v_n;
  end if;

  -- ── Q6. No row moved, no policy or constraint changed ─────────────────────
  select string_agg(t.label, ', ') into v_txt
  from _oh4_org_before b,
       lateral (values
         ('organizations', b.organizations, (select count(*) from admin.organization)),
         ('roots',         b.roots,         (select count(*) from admin.organization where parent_organization_id is null)),
         ('provider rows', b.provider_rows, (select count(*) from admin.platform_provider)),
         ('policies',      b.policies,      (select count(*) from pg_policy where polrelid = 'admin.organization'::regclass)),
         ('constraints',   b.constraints_,  (select count(*) from pg_constraint where conrelid = 'admin.organization'::regclass))
       ) as t(label, before_, after_)
  where t.before_ is distinct from t.after_;
  if v_txt is not null then
    raise exception 'POST-CONDITION Q6 FAILED: % changed. This migration writes no data.', v_txt;
  end if;

  -- ── Q7. The invariant now holds, stated as the invariant ──────────────────
  v_provider := admin.fn_provider_organization_id();
  select count(*) into v_n from admin.organization where parent_organization_id is null and organization_id <> v_provider;
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q7 FAILED: % non-provider root(s) remain.', v_n;
  end if;

  -- ── Q8. M-D posture intact across the whole schema ────────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q8 FAILED: % function(s) in admin are PUBLIC-executable.', v_n;
  end if;

  raise notice 'OH-4 applied. admin.organization now refuses any INSERT with a null parent unless it is the designated provider (organization_id %); fn_protect_organization_hierarchy is untouched at 7bf95f66229e; no row was written.', v_provider;
end
$post$;

commit;
