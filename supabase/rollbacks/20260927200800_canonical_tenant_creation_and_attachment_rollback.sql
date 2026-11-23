-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK — 20260927200800  canonical tenant creation and safe orphan attachment
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS RESTORES
--   admin.fn_protect_organization_hierarchy()   7bf95f66229e → 3cbdc4c75c41
--   admin.fn_create_tenant_organization(...)    dropped
--   Nothing else. The trigger is not re-created; its event list was never changed.
--
-- ⚠️ THIS RESTORES THE POST-M-F STATE, NOT THE PRE-M-F STATE. The target is the body
--    M-F installed. To go further back, run M-F's own rollback afterwards, in order.
--
-- ⚠️ IT REFUSES WHILE ANYTHING STILL CALLS THE CREATION PRIMITIVE. Once the D1
--    onboarding patch lands, fn_complete_organization_onboarding depends on this
--    function; dropping it would leave signup raising "function does not exist" on
--    every new customer. Guard R2 reads the catalog for consumers and stops. Roll the
--    D1 patch back first.
--
-- ⚠️ WHAT ROLLING BACK DOES *NOT* UNDO. Organizations already attached under the
--    provider by the M-G rule stay attached — they are ordinary tenant roots now and
--    every M-F rule already applies to them, so nothing about them is left invalid.
--    What is lost is the ABILITY to attach any further ones: from the moment this
--    commits, a non-provider root is once again unrepairable through a generic UPDATE,
--    and any organization created by an unpatched onboarding flow is stranded outside
--    the canonical hierarchy for good.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

create temp table _mg_rb_pre on commit drop as
select p.oid::regprocedure::text                                       as signature,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL)')              as acl
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

do $$
declare
  v_txt text;
  v_bad text;
begin
  -- ── R1. M-G is actually in effect ──────────────────────────────────────────
  -- ⚠️ DECLARED-STATE DRIVEN, NOT ACTION-INVERTING. This rollback restores a named
  --    body at a named hash; it does not try to undo whatever it finds. If the
  --    catalog is not what M-G left, a human decides, not this script.
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_protect_organization_hierarchy()')), E'\r\n', E'\n'), E'\r', E'\n')), 12)
    into v_txt;
  if v_txt is distinct from '7bf95f66229e' then
    raise exception 'ROLLBACK GUARD R1 FAILED: fn_protect_organization_hierarchy is % , expected the post-M-G body 7bf95f66229e. M-G is not in effect here.', coalesce(v_txt, 'ABSENT');
  end if;
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)')), E'\r\n', E'\n'), E'\r', E'\n')), 12)
    into v_txt;
  if v_txt is distinct from '8f7848141f6e' then
    raise exception 'ROLLBACK GUARD R1 FAILED: fn_create_tenant_organization is % , expected 8f7848141f6e.', coalesce(v_txt, 'ABSENT');
  end if;

  -- ── R2. Nothing calls the creation primitive ───────────────────────────────
  -- ⚠️ COMMENT-STRIPPED BEFORE MATCHING, AND WORD-BOUNDED. A raw text search would
  --    count this function's own COMMENT ON text and any header note that merely
  --    names it, and would refuse a rollback that is actually safe. Block comments
  --    first, then line comments — in that order, because a line comment can live
  --    inside a block comment but not the reverse.
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_bad
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and p.proname <> 'fn_create_tenant_organization'
    and regexp_replace(
          regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'),
          '--[^\n]*', '', 'g') ~ '\mfn_create_tenant_organization\M';
  if v_bad is not null then
    raise exception 'ROLLBACK GUARD R2 FAILED: these routines still call fn_create_tenant_organization: %. Roll the D1 onboarding patch back first, then re-run this.', v_bad;
  end if;

  -- ── R3. M-F's own objects are still where M-F left them ────────────────────
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_tenant_root_organization_id(bigint)')), E'\r\n', E'\n'), E'\r', E'\n')), 12)
    into v_txt;
  if v_txt is distinct from 'c18594894495' then
    raise exception 'ROLLBACK GUARD R3 FAILED: fn_tenant_root_organization_id is % , expected c18594894495. Restoring the M-F trigger body against a different helper is not a state this rollback was reviewed for.', coalesce(v_txt, 'ABSENT');
  end if;

  select pg_get_triggerdef(t.oid) into v_txt
  from pg_trigger t
  join pg_class c on c.oid = t.tgrelid
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'admin' and c.relname = 'organization'
    and t.tgname = 'trg_protect_organization_hierarchy' and not t.tgisinternal;
  if v_txt is null or v_txt !~ 'BEFORE UPDATE OF parent_organization_id, status ON admin\.organization' then
    raise exception 'ROLLBACK GUARD R3 FAILED: the hierarchy trigger is not the M-F shape: %', coalesce(v_txt, 'ABSENT');
  end if;

  raise notice 'Guards passed: M-G is in effect, the creation primitive has no consumers, and M-F''s objects are intact.';
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- RESTORE — the M-F body, verbatim. CREATE OR REPLACE, never DROP: dropping would
-- restore PUBLIC EXECUTE and destroy the dependent RLS policies.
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

  -- ══ 6. PROVIDER IS THE ONLY ROOT ═════════════════════════════════════════
  -- The provider's own row returned above, so anything reaching here is a
  -- non-provider organization and may not become a root.
  if new.parent_organization_id is null then
    raise exception 'Only the platform provider organization may be a root. Organization % cannot be promoted to a root.', new.organization_id;
  end if;

  -- ══ 7. TENANT BOUNDARY ═══════════════════════════════════════════════════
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

drop function admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text);

do $$
declare
  v_txt text;
  v_bad text;
begin
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_protect_organization_hierarchy()')), E'\r\n', E'\n'), E'\r', E'\n')), 12)
    into v_txt;
  if v_txt is distinct from '3cbdc4c75c41' then
    raise exception 'ROLLBACK POST-CONDITION FAILED: fn_protect_organization_hierarchy is % , expected the M-F body 3cbdc4c75c41.', coalesce(v_txt, 'ABSENT');
  end if;

  if to_regprocedure('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)') is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: fn_create_tenant_organization still exists.';
  end if;

  -- Everything else in admin must be byte-identical to how this transaction found it.
  select string_agg(q.line, '; ') into v_bad from (
    select a.signature || ' (' || b.def_hash || ' -> ' || a.def_hash || ')' as line
    from _mg_rb_pre b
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
    raise exception 'ROLLBACK POST-CONDITION FAILED: definitions or ACLs changed that this rollback does not touch: %', v_bad;
  end if;

  raise warning 'M-G rolled back. Organizations already attached under the provider keep their place and remain valid tenant roots, but no further non-provider root can be attached: a generic UPDATE that would repair one is refused again, and any organization an unpatched onboarding flow creates from here on is stranded outside the canonical hierarchy permanently. The creation primitive is gone; onboarding must not be patched to call it while this rollback stands.';
end $$;

commit;

notify pgrst, 'reload schema';
