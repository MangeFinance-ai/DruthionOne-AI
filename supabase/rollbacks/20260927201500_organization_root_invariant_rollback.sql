-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK — 20260927201500  canonical organization root closure  (OH-4)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS REMOVES
--   trg_enforce_organization_root_invariant         on admin.organization
--   admin.fn_enforce_organization_root_invariant()
--
--   Those two objects and nothing else. OH-4 created exactly one trigger and one
--   function and wrote no data, so undoing it is a DROP and a DROP — if this file had
--   to restore a row, the migration did more than it claimed.
--
-- ⚠️ WHAT THIS MUST NOT TOUCH, AND ASSERTS IT DID NOT
--     admin.fn_protect_organization_hierarchy   7bf95f66229e   the UPDATE-side guard
--     trg_protect_organization_hierarchy                       its trigger, UPDATE-only
--     admin.fn_provider_organization_id · admin.platform_provider
--     admin.fn_create_tenant_organization · fn_provider_create_organization
--     admin.fn_create_descendant_organization · fn_complete_organization_onboarding
--     admin.organization — rows, columns, constraints, indexes, policies
--     every D1-owned object
--
-- ⚠️ WHAT THE PLATFORM LOOKS LIKE AFTERWARDS, STATED PLAINLY. The invariant stops being
--    ENFORCED the moment this runs. It does not stop being TRUE: no row moves, and every
--    production writer still creates organizations through the canonical functions, which
--    always write a parent. What returns is the ability for some future writer — a new
--    SECURITY DEFINER routine, a psql session, a restored backup of an older body — to
--    insert a second root without anything objecting. That is precisely the state OH-4
--    was written to end, so rolling back is a decision to accept it again, not a neutral
--    undo.
--
-- ⚠️ IT REFUSES IF THE DATA HAS DRIFTED. R3 checks that the invariant still holds before
--    removing its guard. A non-provider root existing WHILE the guard is installed would
--    mean either the guard was bypassed or it never worked; dropping it quietly in that
--    state would erase the evidence.
--
-- ⚠️ DROP, NOT DROP CASCADE. CASCADE on the function would take the trigger with it
--    silently. Both are named here, in dependency order, so the blast radius is the list.
--
-- Forward: supabase/migrations/20260927201500_organization_root_invariant.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — BASELINE, so PART 3 can prove the blast radius was two objects.
-- ═══════════════════════════════════════════════════════════════════════════════

create temp table _oh4rb_fn_before on commit drop as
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
                    'fn_complete_organization_onboarding', 'fn_move_organization_sibling');

create temp table _oh4rb_org_before on commit drop as
select (select count(*) from admin.organization)                                       as organizations,
       (select count(*) from admin.organization where parent_organization_id is null)  as roots,
       (select count(*) from admin.platform_provider)                                  as provider_rows,
       (select count(*) from pg_trigger where tgrelid = 'admin.organization'::regclass
          and not tgisinternal)                                                        as triggers_,
       (select count(*) from pg_policy where polrelid = 'admin.organization'::regclass) as policies;


-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — GUARDS.
-- ═══════════════════════════════════════════════════════════════════════════════
do $guard$
declare
  v_txt      text;
  v_provider bigint;
  v_n        integer;
begin
  -- ── R1. The objects are present and are the ones OH-4 created ─────────────
  if to_regprocedure('admin.fn_enforce_organization_root_invariant()') is null then
    raise exception 'ROLLBACK GUARD R1 FAILED: admin.fn_enforce_organization_root_invariant() does not exist. OH-4 is not applied, or was already rolled back. Nothing was changed.';
  end if;

  select pg_get_triggerdef(t.oid) into v_txt
  from pg_trigger t
  where t.tgrelid = 'admin.organization'::regclass and t.tgname = 'trg_enforce_organization_root_invariant';
  if v_txt is null then
    raise exception 'ROLLBACK GUARD R1 FAILED: trg_enforce_organization_root_invariant is not attached to admin.organization, though its function exists. Inspect before dropping. Nothing was changed.';
  end if;
  if v_txt !~ 'EXECUTE FUNCTION admin\.fn_enforce_organization_root_invariant\(\)' then
    raise exception 'ROLLBACK GUARD R1 FAILED: trg_enforce_organization_root_invariant does not call the function this file removes (found: %). Nothing was changed.', v_txt;
  end if;

  -- ── R2. Nothing else was built on the function ────────────────────────────
  --    Comment-stripped, so a body that merely mentions the name in a comment is not
  --    counted as a consumer. A trigger function should have no callers at all; if one
  --    appeared, dropping this would break it, and that decision belongs to a person.
  select string_agg(c.sig, ', ' order by c.sig) into v_txt
  from (
    select p.oid::regprocedure::text as sig
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where p.prokind in ('f','p')
      and n.nspname not in ('pg_catalog','information_schema','pg_toast')
      and p.oid <> to_regprocedure('admin.fn_enforce_organization_root_invariant()')
      and regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                         '--[^' || chr(10) || ']*', ' ', 'g') ~ '\mfn_enforce_organization_root_invariant\M'
  ) c;
  if v_txt is not null then
    raise exception 'ROLLBACK GUARD R2 FAILED: % reference(s) fn_enforce_organization_root_invariant. Migrate or remove the consumer first. Nothing was changed.', v_txt;
  end if;

  -- ── R3. ⚠️ THE INVARIANT STILL HOLDS. If it does not, the guard either failed or
  --        was bypassed, and removing it would destroy the evidence of which.
  select count(*) into v_n from admin.platform_provider;
  if v_n <> 1 then
    raise exception 'ROLLBACK GUARD R3 FAILED: admin.platform_provider holds % row(s), expected 1. Nothing was changed.', v_n;
  end if;
  v_provider := admin.fn_provider_organization_id();
  select string_agg(o.organization_id::text || ' (' || o.organization_code || ')', ', ' order by o.organization_id)
    into v_txt
  from admin.organization o
  where o.parent_organization_id is null and o.organization_id is distinct from v_provider;
  if v_txt is not null then
    raise exception 'ROLLBACK GUARD R3 FAILED: non-provider root(s) exist WHILE the guard is installed: %. Either it was bypassed or it never worked; find out which before removing it. Nothing was changed.', v_txt;
  end if;

  -- ── R4. The object this rollback must leave standing is standing ──────────
  if to_regprocedure('admin.fn_protect_organization_hierarchy()') is null then
    raise exception 'ROLLBACK GUARD R4 FAILED: the M-F/M-G hierarchy trigger function is already absent. Something other than OH-4 has been removed from this database; stop and find out what. Nothing was changed.';
  end if;

  raise notice 'Guards passed: the OH-4 trigger and function are present and unconsumed, provider % is the only root, and the hierarchy trigger is intact.', v_provider;
end
$guard$;


-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — THE DROPS. Trigger first, then the function it called.
-- ═══════════════════════════════════════════════════════════════════════════════

drop trigger trg_enforce_organization_root_invariant on admin.organization;

drop function admin.fn_enforce_organization_root_invariant();


-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — POST-CONDITIONS. Both gone, nothing else moved.
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
declare
  v_txt text;
  v_n   integer;
begin
  if to_regprocedure('admin.fn_enforce_organization_root_invariant()') is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: the function still exists.';
  end if;
  if exists (select 1 from pg_trigger t
             where t.tgrelid = 'admin.organization'::regclass
               and t.tgname = 'trg_enforce_organization_root_invariant') then
    raise exception 'ROLLBACK POST-CONDITION FAILED: the trigger still exists.';
  end if;

  -- ── every retained function byte-identical, ACL and owner included ────────
  select string_agg(b.sig || ' (' || b.hash_ || ' -> ' ||
                    coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                                              chr(13), chr(10))), 12), 'ABSENT') || ')', '; ')
    into v_txt
  from _oh4rb_fn_before b
  where to_regprocedure(b.sig) is null
     or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                         chr(13), chr(10))), 12) is distinct from b.hash_
     or coalesce((select array_to_string(p.proacl, ' ') from pg_proc p where p.oid = to_regprocedure(b.sig)), '(null)') is distinct from b.acl
     or coalesce((select pg_get_userbyid(p.proowner) from pg_proc p where p.oid = to_regprocedure(b.sig)), '') is distinct from b.owner_;
  if v_txt is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: %. The DROP took more than the two OH-4 objects with it.', v_txt;
  end if;

  -- ── the UPDATE-side guard is still attached and still UPDATE-only ─────────
  select pg_get_triggerdef(t.oid) into v_txt
  from pg_trigger t
  where t.tgrelid = 'admin.organization'::regclass and t.tgname = 'trg_protect_organization_hierarchy';
  if v_txt is null or v_txt !~ 'BEFORE UPDATE OF parent_organization_id, status' then
    raise exception 'ROLLBACK POST-CONDITION FAILED: trg_protect_organization_hierarchy is not intact (found: %).', coalesce(v_txt, 'MISSING');
  end if;

  -- ── exactly one trigger fewer, and no data moved ──────────────────────────
  select string_agg(t.label, ', ') into v_txt
  from _oh4rb_org_before b,
       lateral (values
         ('organizations', b.organizations, (select count(*) from admin.organization)),
         ('roots',         b.roots,         (select count(*) from admin.organization where parent_organization_id is null)),
         ('provider rows', b.provider_rows, (select count(*) from admin.platform_provider)),
         ('triggers',      b.triggers_ - 1, (select count(*) from pg_trigger where tgrelid = 'admin.organization'::regclass and not tgisinternal)),
         ('policies',      b.policies,      (select count(*) from pg_policy where polrelid = 'admin.organization'::regclass))
       ) as t(label, before_, after_)
  where t.before_ is distinct from t.after_;
  if v_txt is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: % changed. This rollback drops two objects and touches nothing else.', v_txt;
  end if;

  -- ── M-D posture intact ────────────────────────────────────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'ROLLBACK POST-CONDITION FAILED: % function(s) in admin are PUBLIC-executable.', v_n;
  end if;

  raise notice 'OH-4 rolled back. The root invariant is no longer ENFORCED on INSERT; it is still TRUE, because no row was moved and every production writer still creates organizations beneath a parent.';
end
$post$;

commit;
