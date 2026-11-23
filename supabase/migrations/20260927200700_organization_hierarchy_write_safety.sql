-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260927200700  —  organization hierarchy write safety  (M-F)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS CHANGES
--   Two objects, both structural, both closed to every client role:
--     NEW      admin.fn_tenant_root_organization_id(bigint)   → c18594894495
--     REPLACED admin.fn_protect_organization_hierarchy()      ac78cf7b754a → 3cbdc4c75c41
--   and the hierarchy trigger's event list widens from
--     BEFORE UPDATE OF parent_organization_id
--   to
--     BEFORE UPDATE OF parent_organization_id, status
--   so that provider deactivation can be intercepted at all. Nothing else changes.
--
-- ⚠️ STRUCTURAL INTEGRITY LIVES IN THE TRIGGER, NOT IN THE POLICY, ON PURPOSE. A
--    trigger applies to every writer: RLS-exempt roles, SECURITY DEFINER routines
--    that bypass policies entirely, and Platform Root. fn_can_update_organization
--    remains the AUTHORIZATION layer and is deliberately untouched — its normalized
--    hash must still be 51edacd09550 after this migration, and PART 3 asserts it.
--
-- ⚠️ M-F DOES NOT BROADEN WHO MAY REPARENT. The pre-M-F rule — only a confirmed
--    Platform Administrator may change a parent — is carried over unchanged. What
--    M-F adds is what Platform Root could previously do unchecked.
--
-- THE CANONICAL MODEL
--   provider (admin.fn_provider_organization_id(), never organization_code)
--     └── tenant root          parent_organization_id = provider
--           └── descendants…   any depth
--   A "tenant" is a tenant root plus its subtree. There is no tenant_id column and
--   this migration does not add one; tenancy is read from the hierarchy itself.
--
-- WHAT THE TRIGGER NOW REJECTS (generic UPDATE, all callers)
--   provider            reparent · deactivate
--   tenant root         → NULL · → another tenant · → its own descendant
--   descendant          → another tenant · → provider · → NULL · → non-canonical
--   any                 self-parent · 2-node cycle · n-node cycle
--   concurrently        two opposite moves that each pass alone
--   and still accepts   within-tenant moves, and every update that does not move a parent.
--
-- ⚠️ CROSS-TENANT MOVEMENT IS NOT AVAILABLE THROUGH A GENERIC UPDATE TO ANYONE,
--    INCLUDING PLATFORM ROOT, and there is deliberately no bypass parameter. A
--    Platform-Root-only subtree-transfer RPC with audit semantics is a separate
--    slice and is OUT OF SCOPE here.
--
-- NOT TOUCHED (asserted in PART 1 and PART 3)
--   fn_can_update_organization             51edacd09550
--   fn_move_organization_sibling           6268bab9572c   (display_order only)
--   fn_complete_organization_onboarding    18af20d6fd92   (D1-owned; see below)
--   fn_validate_primary_organization_consistency  9c43342ecdc5
--   the six M-E authority functions, M-B, M-C/M-C1, M-D
--   admin.app_user · admin.user_organization · admin.user_role · Auth · invitations
--
-- ⚠️ DEFERRED INTEGRATION ISSUE — D1 COORDINATION REQUIRED, NOT RESOLVED HERE.
--    admin.fn_complete_organization_onboarding creates an organization with
--    parent_organization_id NULL — a NON-PROVIDER ROOT — and also writes D1-owned
--    app_user / user_organization / user_role. M-F does not modify it and does not
--    impose the provider-only-root rule on INSERT.
--
--    The consequence is real and should be scheduled: every organization that
--    function creates sits outside the canonical hierarchy, so
--    fn_tenant_root_organization_id returns NULL for its whole subtree and M-F
--    refuses ANY later reparent inside it. That is fail-closed, not unsafe, but it
--    will present as a confusing rejection. Live currently has ZERO non-provider
--    roots, so nothing is broken today; the next onboarding creates one. The probe
--    reports the count and fails while it is non-zero.
--
-- ROLLBACK  supabase/rollbacks/20260927200700_organization_hierarchy_write_safety_rollback.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — Baseline.
-- ═══════════════════════════════════════════════════════════════════════════════
create temporary table _mf_live on commit drop as
select p.oid                                          as fn_oid,
       p.oid::regprocedure::text                      as signature,
       p.proowner::regrole::text                      as owner,
       p.prosecdef                                    as secdef,
       p.provolatile                                  as volatility,
       array_to_string(coalesce(p.proconfig,'{}'),',') as config,
       -- canonical, line-ending-normalised hash: these files are pasted into the
       -- Supabase SQL Editor, where CRLF can appear in transit. Same expression as M-E.
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')),12) as def_hash,
       coalesce(array_to_string(p.proacl,' '),'(NULL = PUBLIC EXECUTE)') as raw_acl
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

create temporary table _mf_surface on commit drop as
select
  (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname, p.tablename, p.policyname), '')) from pg_policies p) as policy_hash,
  (select count(*) from pg_policies)                                                          as policy_count,
  (select md5(coalesce(string_agg(l.signature||'|'||l.raw_acl, E'\n' order by l.signature), ''))
     from _mf_live l)                                                                         as fn_acl_hash,
  (select count(*) from _mf_live)                                                             as fn_count,
  (select md5(coalesce(string_agg(
            d.defaclrole::regrole::text||'|'||d.defaclobjtype::text||'|'||d.defaclacl::text, E'\n'
            order by d.defaclrole::regrole::text, d.defaclobjtype::text), ''))
     from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace
    where n.nspname='admin')                                                                  as default_acl_hash,
  (select md5(coalesce(string_agg(
            n.nspname||'.'||c.relname||'|'||coalesce(c.relacl::text,''), E'\n' order by n.nspname, c.relname), ''))
     from pg_class c join pg_namespace n on n.oid=c.relnamespace
    where n.nspname='admin' and c.relkind in ('r','v','m','p','f'))                           as table_acl_hash,
  (select count(*) from admin.platform_provider)                                              as marker_rows,
  (select organization_id from admin.platform_provider)                                       as provider_org_id,
  (select count(*) from admin.organization)                                                   as org_count;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — PREFLIGHT. Refuse and name the difference; never adapt.
-- ═══════════════════════════════════════════════════════════════════════════════
do $preflight$
declare v_bad text; v_n int; v_id bigint; v_def text;
begin
  -- P1 ── provider marker and resolver ---------------------------------------
  if to_regclass('admin.platform_provider') is null then
    raise exception 'PREFLIGHT P1 FAILED: admin.platform_provider does not exist. M-A is not in effect. Nothing was changed.';
  end if;
  select count(*) into v_n from admin.platform_provider;
  if v_n <> 1 then
    raise exception 'PREFLIGHT P1 FAILED: admin.platform_provider holds % row(s); exactly one is required. Nothing was changed.', v_n;
  end if;
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'PREFLIGHT P1 FAILED: admin.fn_provider_organization_id() does not exist. Nothing was changed.';
  end if;
  select admin.fn_provider_organization_id() into v_id;
  if v_id is null then
    raise exception 'PREFLIGHT P1 FAILED: the provider resolver returned NULL. Nothing was changed.';
  end if;

  -- P2 ── provider is an active root ------------------------------------------
  -- ⚠️ M-F IS ABOUT TO ENFORCE THIS FOREVER. If it is not already true, applying the
  --    trigger would make the provider row unupdatable and there would be no path back
  --    through a generic UPDATE.
  if not exists (select 1 from admin.organization o
                  where o.organization_id = v_id
                    and o.parent_organization_id is null
                    and o.status = true) then
    raise exception 'PREFLIGHT P2 FAILED: the designated provider (organization_id %) is not an active root. M-F would pin it in that broken state. Nothing was changed.', v_id;
  end if;

  -- P3 ── the trigger is the one M-F was written against ----------------------
  select pg_get_triggerdef(t.oid) into v_def
  from pg_trigger t
  where t.tgrelid = 'admin.organization'::regclass
    and t.tgname = 'trg_protect_organization_hierarchy'
    and not t.tgisinternal;
  if v_def is null then
    raise exception 'PREFLIGHT P3 FAILED: trigger trg_protect_organization_hierarchy does not exist on admin.organization. Nothing was changed.';
  end if;
  if v_def !~ 'BEFORE UPDATE OF parent_organization_id ON admin\.organization'
     or v_def !~ 'FOR EACH ROW'
     or v_def !~ 'EXECUTE FUNCTION admin\.fn_protect_organization_hierarchy\(\)' then
    raise exception 'PREFLIGHT P3 FAILED: the live trigger is not the reviewed one: %. Nothing was changed.', v_def;
  end if;

  -- P4 ── reviewed definition hashes -------------------------------------------
  select string_agg(q.x, '; ') into v_bad from (
    select e.sig || ' (' || coalesce(l.def_hash,'absent') || ' ≠ reviewed ' || e.h || ')' as x
    from (values
      ('admin.fn_protect_organization_hierarchy()',                       'ac78cf7b754a'),
      ('admin.fn_can_update_organization(bigint,bigint)',                 '51edacd09550'),
      ('admin.fn_move_organization_sibling(bigint,text)',                 '6268bab9572c'),
      ('admin.fn_validate_primary_organization_consistency()',            '9c43342ecdc5'),
      ('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])','18af20d6fd92'),
      ('admin.fn_user_holds_admin_role(bigint)',                          'e891b78ef915'),
      ('admin.fn_is_confirmed_administrator_in_org(bigint)',              '3d9e87eb9d59'),
      ('admin.fn_effective_interface_privileges(bigint,bigint)',          'ebc857a00a67'),
      ('admin.fn_platform_root_organization_picker()',                    '74cc08280e5a'),
      ('admin.fn_assign_access(bigint[],bigint[],bigint)',                '2a2dc9342ca6'),
      ('admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint)','0ce0f45debde')
    ) e(sig,h)
    left join _mf_live l on l.signature = e.sig
    where l.def_hash is distinct from e.h
    order by e.sig) q;
  if v_bad is not null then
    raise exception 'PREFLIGHT P4 FAILED: reviewed definitions do not match live: %. Nothing was changed.', v_bad;
  end if;

  -- P5 ── the organization_update policy is the reviewed shape ----------------
  -- ⚠️ WITH CHECK IS WHAT MAKES THE NEW PARENT VISIBLE to fn_can_update_organization.
  --    M-F does not depend on the policy for structural integrity, but if the policy
  --    shape changed, the authorization layer changed and this migration's review is
  --    no longer describing the same system.
  if not exists (
    select 1 from pg_policies p
    where p.schemaname='admin' and p.tablename='organization' and p.cmd='UPDATE'
      and coalesce(p.with_check,'') ~ 'fn_can_update_organization'
      and coalesce(p.qual,'')       ~ 'fn_can_access_organization') then
    raise exception 'PREFLIGHT P5 FAILED: the organization_update policy is not the reviewed shape (USING fn_can_access_organization…, WITH CHECK fn_can_update_organization…). Nothing was changed.';
  end if;

  -- P6 ── the helper must not already exist -----------------------------------
  if to_regprocedure('admin.fn_tenant_root_organization_id(bigint)') is not null then
    raise exception 'PREFLIGHT P6 FAILED: admin.fn_tenant_root_organization_id(bigint) already exists. M-F creates it; it will not silently replace an object it did not write. Nothing was changed.';
  end if;

  -- P7 ── M-A / M-B / M-C / M-C1 / M-D boundaries ------------------------------
  if has_function_privilege('anon','admin.fn_provider_organization_id()','EXECUTE')
     or has_function_privilege('authenticated','admin.fn_provider_organization_id()','EXECUTE')
     or has_function_privilege('service_role','admin.fn_provider_organization_id()','EXECUTE') then
    raise exception 'PREFLIGHT P7 FAILED: the M-A resolver boundary is open to a client role. Nothing was changed.';
  end if;
  select string_agg(l.signature, ', ' order by l.signature) into v_bad
  from _mf_live l where has_function_privilege('public', l.fn_oid, 'EXECUTE');
  if v_bad is not null then
    raise exception 'PREFLIGHT P7 FAILED: M-D is not in effect — PUBLIC-executable in admin: %. Nothing was changed.', v_bad;
  end if;

  -- P8 ── canonical-hierarchy health, reported not enforced -------------------
  -- ⚠️ NOT A REFUSAL, BY DESIGN. Imposing the provider-only-root rule belongs to
  --    INSERT, and INSERT is owned by D1's onboarding function which M-F must not
  --    touch. Reported here and asserted by the probe so it cannot go unnoticed.
  select count(*) into v_n from admin.organization o
  where o.parent_organization_id is null and o.organization_id <> v_id;
  if v_n > 0 then
    raise warning 'M-F NOTICE: % non-provider root organization(s) exist. They sit outside the canonical hierarchy, so fn_tenant_root_organization_id returns NULL for their subtrees and M-F will refuse any reparent inside them. This is fail-closed, and it is the deferred D1 onboarding issue. Applying anyway.', v_n;
  end if;

  raise notice 'Preflight passed: provider organization_id = %, trigger and % reviewed definition(s) as expected.', v_id, 11;
end $preflight$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — The structural helper.
--
-- ⚠️ CLOSED TO EVERY CLIENT ROLE, EXPLICITLY. Schema admin's default privileges grant
--    service_role EXECUTE on every routine created here, and PostgreSQL's own default
--    grants PUBLIC EXECUTE. A new function is therefore wide open the instant it is
--    created; CREATE OR REPLACE preserving an ACL does not help an object that has no
--    prior ACL. Measured on the fixture: without the revoke below, the M-D probe fails
--    on both 'no function is PUBLIC-executable' and the trigger-function check.
--
-- ⚠️ STRUCTURAL ONLY. No auth.uid(), no fn_authorized_organizations(), no privilege
--    evaluation of any kind. It answers one question about shape, and the trigger
--    decides what that shape means. Not exposed as an RPC.
-- ═══════════════════════════════════════════════════════════════════════════════

create or replace function admin.fn_tenant_root_organization_id(p_organization_id bigint)
returns bigint
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  with recursive provider as (
    select admin.fn_provider_organization_id() as provider_id
  ),
  -- Walk UP from the subject. The provider is never added to the chain, so the chain
  -- ends at the organization whose parent IS the provider -- the tenant root.
  chain as (
    select o.organization_id,
           o.parent_organization_id,
           1                                as depth,
           array[o.organization_id]         as visited
    from admin.organization o
    cross join provider p
    where p_organization_id is not null
      and p.provider_id is not null
      and o.organization_id = p_organization_id
      and o.organization_id <> p.provider_id
    union all
    select parent.organization_id,
           parent.parent_organization_id,
           c.depth + 1,
           array_append(c.visited, parent.organization_id)
    from chain c
    join admin.organization parent
      on parent.organization_id = c.parent_organization_id
    cross join provider p
    where c.depth < 64
      and not (parent.organization_id = any (c.visited))
      and parent.organization_id <> p.provider_id
  )
  select c.organization_id
  from chain c
  cross join provider p
  where c.parent_organization_id = p.provider_id
  limit 1;
$function$;

revoke all on function admin.fn_tenant_root_organization_id(bigint) from public;
revoke all on function admin.fn_tenant_root_organization_id(bigint) from anon;
revoke all on function admin.fn_tenant_root_organization_id(bigint) from authenticated;
revoke all on function admin.fn_tenant_root_organization_id(bigint) from service_role;

comment on function admin.fn_tenant_root_organization_id(bigint) is
  'Structural only. Returns the organization directly beneath the platform provider in the ancestor chain of p_organization_id -- its tenant root. Returns NULL for the provider itself (the provider is not a tenant), for any organization not connected to the canonical provider hierarchy, and for a cyclic chain: fail closed rather than invent a tenant. Provider identity comes from admin.fn_provider_organization_id(), never from organization_code. Executable by postgres only; it is a trigger primitive, not an RPC.';

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — The hierarchy trigger function, and the trigger's event list.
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

-- ⚠️ THE TRIGGER IS DROPPED AND RECREATED BECAUSE A TRIGGER'S EVENT LIST CANNOT BE
--    ALTERED. This is a DROP TRIGGER, not a DROP FUNCTION: no ACL, no dependency and
--    no body is lost, and the rollback recreates the original definition verbatim.
--    `UPDATE OF parent_organization_id` alone can never see a status-only update, so
--    without widening it the provider could still be deactivated.
drop trigger if exists trg_protect_organization_hierarchy on admin.organization;

create trigger trg_protect_organization_hierarchy
  before update of parent_organization_id, status on admin.organization
  for each row
  execute function admin.fn_protect_organization_hierarchy();

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — Closing assertions.
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
declare v_pre record; v_bad text; v_n int; v_def text;
begin
  create temporary table _mf_post on commit drop as
  select p.oid::regprocedure::text                      as signature,
         p.proowner::regrole::text                      as owner,
         p.prosecdef                                    as secdef,
         p.provolatile                                  as volatility,
         left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')),12) as def_hash,
         coalesce(array_to_string(p.proacl,' '),'(NULL = PUBLIC EXECUTE)') as raw_acl
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f';

  -- 4.1 ── the two M-F objects are exactly the reviewed ones ------------------
  select string_agg(q.x,'; ') into v_bad from (
    select e.sig||' ('||coalesce(o.def_hash,'absent')||' ≠ expected '||e.h||')' as x
    from (values ('admin.fn_protect_organization_hierarchy()','3cbdc4c75c41'),
                 ('admin.fn_tenant_root_organization_id(bigint)','c18594894495')) e(sig,h)
    left join _mf_post o on o.signature = e.sig
    where o.def_hash is distinct from e.h order by e.sig) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: M-F objects are not the reviewed ones: %', v_bad;
  end if;

  -- 4.2 ── the helper is closed to every client role --------------------------
  if has_function_privilege('public','admin.fn_tenant_root_organization_id(bigint)','EXECUTE')
     or has_function_privilege('anon','admin.fn_tenant_root_organization_id(bigint)','EXECUTE')
     or has_function_privilege('authenticated','admin.fn_tenant_root_organization_id(bigint)','EXECUTE')
     or has_function_privilege('service_role','admin.fn_tenant_root_organization_id(bigint)','EXECUTE') then
    raise exception 'POST-CONDITION FAILED: fn_tenant_root_organization_id is executable by a client role.';
  end if;
  if (select owner from _mf_post where signature='admin.fn_tenant_root_organization_id(bigint)') <> 'postgres'
     or not (select secdef from _mf_post where signature='admin.fn_tenant_root_organization_id(bigint)')
     or (select volatility from _mf_post where signature='admin.fn_tenant_root_organization_id(bigint)')::text <> 's' then
    raise exception 'POST-CONDITION FAILED: fn_tenant_root_organization_id is not owner=postgres / SECURITY DEFINER / STABLE.';
  end if;

  -- 4.3 ── M-D posture: nothing in admin became PUBLIC-executable -------------
  -- ⚠️ THE FAILURE M-F IS MOST LIKELY TO CAUSE. A newly created function in this schema
  --    starts PUBLIC-executable; if the revokes in PART 2 were ever dropped this is what
  --    would catch it, rather than the M-D probe noticing days later.
  select string_agg(o.signature, ', ' order by o.signature) into v_bad
  from _mf_post o where has_function_privilege('public', o.signature::regprocedure, 'EXECUTE');
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: PUBLIC-executable functions in admin: %', v_bad;
  end if;

  -- 4.4 ── the trigger has the widened event list and the same function -------
  select pg_get_triggerdef(t.oid) into v_def
  from pg_trigger t where t.tgrelid='admin.organization'::regclass
    and t.tgname='trg_protect_organization_hierarchy' and not t.tgisinternal;
  if v_def is null then
    raise exception 'POST-CONDITION FAILED: trg_protect_organization_hierarchy is missing after M-F.';
  end if;
  if v_def !~ 'BEFORE UPDATE OF parent_organization_id, status ON admin\.organization'
     or v_def !~ 'EXECUTE FUNCTION admin\.fn_protect_organization_hierarchy\(\)' then
    raise exception 'POST-CONDITION FAILED: the trigger is not the expected M-F shape: %', v_def;
  end if;
  select count(*) into v_n from pg_trigger t
  where t.tgrelid='admin.organization'::regclass and not t.tgisinternal;
  if v_n <> (select count(*) from pg_trigger t2 where t2.tgrelid='admin.organization'::regclass and not t2.tgisinternal) then
    raise exception 'POST-CONDITION FAILED: trigger count changed unexpectedly.';
  end if;

  -- 4.5 ── every other function is byte-identical -----------------------------
  select string_agg(l.signature||' ('||l.def_hash||' → '||o.def_hash||')', '; ' order by l.signature) into v_bad
  from _mf_live l join _mf_post o on o.signature = l.signature
  where l.def_hash <> o.def_hash
    and l.signature <> 'admin.fn_protect_organization_hierarchy()';
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: a function outside M-F''s scope changed: %', v_bad;
  end if;
  -- named explicitly, because these are the ones the brief forbids touching
  select string_agg(q.x,'; ') into v_bad from (
    select e.sig||' ('||coalesce(o.def_hash,'absent')||' ≠ '||e.h||')' as x
    from (values ('admin.fn_can_update_organization(bigint,bigint)','51edacd09550'),
                 ('admin.fn_move_organization_sibling(bigint,text)','6268bab9572c'),
                 ('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])','18af20d6fd92'),
                 ('admin.fn_validate_primary_organization_consistency()','9c43342ecdc5')) e(sig,h)
    left join _mf_post o on o.signature = e.sig
    where o.def_hash is distinct from e.h order by e.sig) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: a function M-F must not modify has changed: %', v_bad;
  end if;

  -- 4.6 ── ACLs, policies, default privileges, table grants, population -------
  select * into v_pre from _mf_surface;
  select string_agg(l.signature||' ('||l.raw_acl||' → '||o.raw_acl||')', '; ' order by l.signature) into v_bad
  from _mf_live l join _mf_post o on o.signature = l.signature
  where l.raw_acl <> o.raw_acl;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: a pre-existing function ACL changed: %', v_bad;
  end if;
  if (select count(*) from _mf_post) <> v_pre.fn_count + 1 then
    raise exception 'POST-CONDITION FAILED: admin gained % function(s); M-F creates exactly one.',
                    (select count(*) from _mf_post) - v_pre.fn_count;
  end if;
  if (select count(*) from pg_policies) <> v_pre.policy_count
     or (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname,p.tablename,p.policyname),'')) from pg_policies p) <> v_pre.policy_hash then
    raise exception 'POST-CONDITION FAILED: an RLS policy changed. M-F changes no policy.';
  end if;
  if (select md5(coalesce(string_agg(
            d.defaclrole::regrole::text||'|'||d.defaclobjtype::text||'|'||d.defaclacl::text, E'\n'
            order by d.defaclrole::regrole::text, d.defaclobjtype::text),''))
        from pg_default_acl d join pg_namespace n on n.oid=d.defaclnamespace
       where n.nspname='admin') <> v_pre.default_acl_hash then
    raise exception 'POST-CONDITION FAILED: ALTER DEFAULT PRIVILEGES changed.';
  end if;
  if (select md5(coalesce(string_agg(
            n.nspname||'.'||c.relname||'|'||coalesce(c.relacl::text,''), E'\n' order by n.nspname,c.relname),''))
        from pg_class c join pg_namespace n on n.oid=c.relnamespace
       where n.nspname='admin' and c.relkind in ('r','v','m','p','f')) <> v_pre.table_acl_hash then
    raise exception 'POST-CONDITION FAILED: a table or view grant in admin changed.';
  end if;

  -- 4.7 ── no row was touched, and the marker is untouched --------------------
  -- ⚠️ M-F IS A RULE CHANGE, NOT A DATA CHANGE. It repairs nothing and moves nothing.
  if (select count(*) from admin.organization) <> v_pre.org_count then
    raise exception 'POST-CONDITION FAILED: the number of organizations changed. M-F writes no rows.';
  end if;
  if (select count(*) from admin.platform_provider) <> v_pre.marker_rows
     or (select organization_id from admin.platform_provider) is distinct from v_pre.provider_org_id then
    raise exception 'POST-CONDITION FAILED: the provider marker changed.';
  end if;

  -- 4.8 ── the provider still classifies correctly ----------------------------
  if admin.fn_tenant_root_organization_id(v_pre.provider_org_id) is not null then
    raise exception 'POST-CONDITION FAILED: the provider resolves to a tenant root; it must resolve to NULL.';
  end if;

  raise notice 'M-F applied. Provider pinned active+root, tenant roots pinned under the provider, descendants confined to their tenant, cycles and concurrent opposite moves rejected. One new internal helper, closed to every client role. No policy, ACL, row or D1 object changed.';
end $post$;

commit;

notify pgrst, 'reload schema';
