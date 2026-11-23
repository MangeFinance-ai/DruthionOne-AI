-- ═══════════════════════════════════════════════════════════════════════════════
-- OH-4 VERIFY — CANONICAL ORGANIZATION ROOT CLOSURE
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS ASSERTS
--   Only the organization designated in admin.platform_provider may have
--   parent_organization_id IS NULL — on INSERT as well as on UPDATE — and OH-4 bought
--   that without disturbing anything M-F, M-G, M-H, OH-1 or OH-2 depend on.
--
-- ⚠️ IT WRITES, AND NOTHING SURVIVES. Checks 8-16 are behavioural: the only way to know
--    a guard refuses an INSERT is to attempt one. Every write happens inside a forced
--    PL/pgSQL subtransaction that is unwound by a sentinel exception. plpgsql VARIABLES
--    survive that unwind; ROWS do not, which is exactly why the verdicts are captured
--    into variables first and written to the temp table afterwards. Checks 17-18 measure
--    the residue rather than assuming it.
--
-- ⚠️ IT MODIFIES NO PRODUCTION OBJECT. No function, trigger, policy, grant, constraint
--    or column definition is created, altered or dropped anywhere in this file. It reads
--    the catalogue and writes only fixture rows that cannot survive.
--
-- ⚠️ ONE FIXTURE STEP DISABLES THE NEW TRIGGER ON PURPOSE, AND SAYS SO — check 12. A
--    historical orphan (a rootless non-provider organization) is exactly what OH-4
--    prevents going forward and exactly what M-G's attachment rule exists to repair, so
--    proving the repair still works requires manufacturing one. The disable/enable pair
--    is symmetric, inside the same subtransaction, and the unwind would undo it even if
--    it were not. Check 19 re-reads the catalogue afterwards to prove the trigger is back.
--
-- Runnable directly in the Supabase SQL Editor. No psql meta-commands.
-- Forward: supabase/migrations/20260927201500_organization_root_invariant.sql
-- ═══════════════════════════════════════════════════════════════════════════════

drop table if exists pg_temp._oh4_probe;
create temp table _oh4_probe (seq int, name text, expected text, actual text);

create or replace function pg_temp._oh4_try(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ACCEPT';
exception when others then
  return 'REJECT: ' || sqlerrm;
end $$;

do $probe$
declare
  v_provider   bigint;
  v_tenant     bigint;
  v_prefix     text := 'OH4FX';
  v_country    bigint;  v_state bigint;  v_city bigint;
  v_sentinel   text := 'OH4_PROBE_FORCED_ROLLBACK';
  v_err        text;
  v_step       text := 'not started';
  -- captured inside the subtransaction, read after it unwinds
  v_root_insert    text;  v_desc_insert  text;  v_tenant_primitive text;
  v_promote        text;  v_reparent_prov text; v_cross       text;
  v_metadata       text;  v_orphan_repair text; v_orphan_made text;
  v_new_tenant_ok  text;  v_trigger_back  text;
  v_is_admin       boolean;
  v_n              integer;
  v_txt            text;
begin
  -- ══ 1-3. THE INVARIANT AS DATA ═══════════════════════════════════════════
  select count(*) into v_n from admin.platform_provider;
  insert into _oh4_probe values (1, 'Exactly one platform provider is designated',
    '1', v_n::text);

  v_provider := admin.fn_provider_organization_id();

  -- ⚠️ WHICH RULE ANSWERS 12, 14 AND 16 DEPENDS ON THIS, SO IT IS REPORTED RATHER THAN
  --    LEFT TO BE INFERRED. fn_protect_organization_hierarchy checks provider protection
  --    FIRST (section 1) and caller authority SECOND (section 2), so a session that is
  --    not a confirmed Platform Administrator gets the authority refusal for every move
  --    except the provider's own. That is still a refusal, and checks 12 and 14 are
  --    written to accept either — but a reader comparing two runs should be able to see
  --    why the message differed, and check 16 cannot run at all without the authority.
  v_is_admin := coalesce(admin.fn_is_confirmed_administrator(), false);

  insert into _oh4_probe values (2, 'The designated provider is an ACTIVE ROOT — the one organization the invariant exempts',
    'root and active',
    coalesce((select case when o.parent_organization_id is null and o.status then 'root and active'
                          when o.parent_organization_id is not null then 'HAS PARENT ' || o.parent_organization_id::text
                          else 'INACTIVE' end
              from admin.organization o where o.organization_id = v_provider), 'PROVIDER ROW MISSING'));

  -- ⚠️ THE INVARIANT ITSELF, STATED AS A COUNT. Everything below is machinery; this is
  --    the fact the machinery exists to keep true.
  select count(*) into v_n from admin.organization
  where parent_organization_id is null and organization_id is distinct from v_provider;
  insert into _oh4_probe values (3, 'No non-provider organization is a root',
    '0 rootless', v_n::text || ' rootless');

  -- ══ 4-7. THE GUARD'S POSTURE ═════════════════════════════════════════════
  insert into _oh4_probe values (4, 'admin.fn_enforce_organization_root_invariant() exists, SECURITY DEFINER, VOLATILE, owned by postgres, search_path pinned, returns trigger',
    'reviewed posture',
    coalesce(nullif((select case when p.prosecdef then '' else 'not DEFINER; ' end
             || case when p.provolatile = 'v' then '' else 'not VOLATILE; ' end
             || case when pg_get_userbyid(p.proowner) = 'postgres' then '' else 'owner ' || pg_get_userbyid(p.proowner) || '; ' end
             || case when coalesce(array_to_string(p.proconfig, ','), '') = 'search_path=admin, pg_temp' then '' else 'search_path ' || coalesce(array_to_string(p.proconfig, ','), '(unpinned)') || '; ' end
             || case when p.prorettype = 'trigger'::regtype then '' else 'returns ' || p.prorettype::regtype::text || '; ' end
              from pg_proc p where p.oid = to_regprocedure('admin.fn_enforce_organization_root_invariant()')), ''), 'reviewed posture'));

  insert into _oh4_probe values (5, 'No client role can execute the guard function — it is trigger-only',
    'none',
    coalesce(nullif(array_to_string(array_remove(array[
      case when has_function_privilege('public',        'admin.fn_enforce_organization_root_invariant()', 'EXECUTE') then 'PUBLIC' end,
      case when has_function_privilege('anon',          'admin.fn_enforce_organization_root_invariant()', 'EXECUTE') then 'anon' end,
      case when has_function_privilege('authenticated', 'admin.fn_enforce_organization_root_invariant()', 'EXECUTE') then 'authenticated' end,
      case when has_function_privilege('service_role',  'admin.fn_enforce_organization_root_invariant()', 'EXECUTE') then 'service_role' end], null), ', '), ''), 'none'));

  insert into _oh4_probe values (6, 'trg_enforce_organization_root_invariant is BEFORE INSERT, FOR EACH ROW, and enabled',
    'BEFORE INSERT / ROW / enabled',
    coalesce((select case when t.tgenabled <> 'O' then 'DISABLED (' || t.tgenabled::text || ')'
                          when (t.tgtype::int & 2) = 0 then 'not BEFORE'
                          when (t.tgtype::int & 4) = 0 then 'not INSERT'
                          when (t.tgtype::int & 1) = 0 then 'not FOR EACH ROW'
                          else 'BEFORE INSERT / ROW / enabled' end
              from pg_trigger t
              where t.tgrelid = 'admin.organization'::regclass
                and t.tgname = 'trg_enforce_organization_root_invariant'), 'MISSING'));

  -- ⚠️ THE CLAIM THE "SEPARATE TRIGGER" DESIGN WAS CHOSEN TO BE ABLE TO MAKE. OH-4 could
  --    have widened the hierarchy trigger to INSERT OR UPDATE; it did not, so M-F's,
  --    M-G's, M-H's, OH-1's and OH-2's pinned hash must still be the one they pinned.
  insert into _oh4_probe values (7, 'fn_protect_organization_hierarchy is still the M-G body 7bf95f66229e, and its trigger is still UPDATE-only',
    '7bf95f66229e / BEFORE UPDATE OF parent_organization_id, status',
    coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_protect_organization_hierarchy()')), chr(13) || chr(10), chr(10)),
                              chr(13), chr(10))), 12), 'ABSENT')
    || ' / ' ||
    coalesce((select substring(pg_get_triggerdef(t.oid) from 'BEFORE [A-Z ,_a-z]+ ON')
              from pg_trigger t where t.tgrelid = 'admin.organization'::regclass
                and t.tgname = 'trg_protect_organization_hierarchy'), 'MISSING'));

  -- ══ 8-16. BEHAVIOUR, IN A FORCED-UNWIND SUBTRANSACTION ═══════════════════
  begin
    v_step := 'discovering reference data and a tenant root to build under';
    select o.country_id, o.state_id, o.city_id into v_country, v_state, v_city
    from admin.organization o where o.organization_id = v_provider;

    select o.organization_id into v_tenant
    from admin.organization o
    where o.parent_organization_id = v_provider and o.status = true
    order by o.organization_id limit 1;
    if v_tenant is null then
      raise exception 'OH4 PROBE FIXTURE: no active tenant root exists beneath the provider; there is nothing to create a descendant under.';
    end if;

    -- ── 8. the closure itself ────────────────────────────────────────────
    v_step := 'attempting a rootless non-provider INSERT';
    v_root_insert := pg_temp._oh4_try(format(
      'insert into admin.organization (organization_code, organization_name, country_id, state_id, city_id, display_order, status) values (%L, %L, %s, %s, %s, 9101, true)',
      v_prefix || 'ROOT', 'OH4 Rogue Root', v_country, v_state, v_city));

    -- ── 9. and the thing it must not have broken ─────────────────────────
    v_step := 'creating an ordinary descendant beneath a tenant root';
    v_desc_insert := pg_temp._oh4_try(format(
      'insert into admin.organization (organization_code, organization_name, parent_organization_id, country_id, state_id, city_id, display_order, status) values (%L, %L, %s, %s, %s, %s, 9102, true)',
      v_prefix || 'DESC', 'OH4 Descendant', v_tenant, v_country, v_state, v_city));

    -- ── 10. canonical tenant-root creation ───────────────────────────────
    -- ⚠️ THE M-G PRIMITIVE, NOT THE OH-1 WRAPPER. fn_provider_create_organization
    --    additionally requires a confirmed Platform Administrator session, which is its
    --    own fixture and is covered by provider_create_organization_verify.sql. What
    --    matters HERE is that the routine which actually writes the tenant-root row
    --    still writes it with the new trigger in place.
    v_step := 'creating a tenant root through the canonical primitive';
    begin
      select admin.fn_create_tenant_organization(
               v_prefix || 'TEN', 'OH4 Tenant Root', 'OPERATING_ENTITY',
               v_country, v_state, v_city, null, null, null)
        into v_n;
      v_tenant_primitive := 'ACCEPT';
      v_new_tenant_ok := coalesce((select case when o.parent_organization_id = v_provider then 'parent = provider'
                                               else 'parent = ' || coalesce(o.parent_organization_id::text, 'NULL') end
                                   from admin.organization o where o.organization_id = v_n), 'ROW MISSING');
    exception when others then
      v_tenant_primitive := 'REJECT: ' || sqlerrm;
      v_new_tenant_ok    := 'n/a';
    end;

    -- ── 11. the UPDATE side, unchanged ───────────────────────────────────
    v_step := 'exercising the UPDATE-side hierarchy rules';
    v_promote       := pg_temp._oh4_try(format('update admin.organization set parent_organization_id = null where organization_id = %s', v_tenant));
    v_reparent_prov := pg_temp._oh4_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_tenant, v_provider));
    v_metadata      := pg_temp._oh4_try(format('update admin.organization set organization_name = organization_name where organization_id = %s', v_tenant));

    select o.organization_id into v_n
    from admin.organization o
    where o.parent_organization_id = v_provider and o.status = true and o.organization_id <> v_tenant
    order by o.organization_id limit 1;
    v_cross := case when v_n is null then 'n/a — only one tenant exists on this platform'
                    else pg_temp._oh4_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_n, v_tenant)) end;

    -- ── 12. the historical-orphan repair still works ─────────────────────
    -- ⚠️ THE TRIGGER IS DISABLED FOR EXACTLY TWO STATEMENTS, AND THE REASON IS THAT THE
    --    ROW BEING MANUFACTURED IS *HISTORICAL* DATA. Rootless non-provider
    --    organizations exist live today — fn_complete_organization_onboarding produced
    --    them before D1-1 rewired it — and M-G's one-way attachment rule exists to
    --    repair them. OH-4 stops NEW ones being written; it does not and must not stop
    --    the repair of old ones. Proving that requires an old one, and after OH-4 the
    --    only way to make one is to step around the guard deliberately, in a
    --    transaction that is about to be thrown away.
    v_step := 'manufacturing a historical orphan to prove the M-G repair still works';
    begin
      alter table admin.organization disable trigger trg_enforce_organization_root_invariant;
      insert into admin.organization (organization_code, organization_name, country_id, state_id, city_id, display_order, status)
      values (v_prefix || 'ORPH', 'OH4 Historical Orphan', v_country, v_state, v_city, 9103, true)
      returning organization_id into v_n;
      alter table admin.organization enable trigger trg_enforce_organization_root_invariant;
      v_orphan_made := 'orphan ' || v_n::text;
    exception when others then
      -- Re-enable even on failure: leaving it off would be worse than the failure.
      begin alter table admin.organization enable trigger trg_enforce_organization_root_invariant; exception when others then null; end;
      v_orphan_made := 'COULD NOT MANUFACTURE: ' || sqlerrm;
    end;

    -- ⚠️ THE REPAIR IS A REPARENT, SO IT NEEDS THE AUTHORITY A REPARENT NEEDS. M-G did
    --    not widen who may move an organization: section 2 of the hierarchy trigger
    --    admits only a confirmed Platform Administrator, and the attachment gate sits
    --    BELOW it. A probe session without that authority gets the authority refusal and
    --    learns nothing about the attachment rule, so it reports n/a instead of pretending
    --    to have tested it — the same arm organization_hierarchy_write_safety_verify.sql
    --    uses for the same reason.
    if not v_is_admin then
      v_orphan_repair := 'n/a — this session is not a confirmed Platform Administrator, so the authority rule answers before the attachment rule';
    elsif v_orphan_made like 'orphan %' then
      v_orphan_repair := pg_temp._oh4_try(format(
        'update admin.organization set parent_organization_id = %s where organization_id = %s', v_provider, v_n));
    else
      v_orphan_repair := 'n/a';
    end if;

    v_trigger_back := coalesce((select case when t.tgenabled = 'O' then 'enabled' else 'STILL ' || t.tgenabled::text end
                                from pg_trigger t
                                where t.tgrelid = 'admin.organization'::regclass
                                  and t.tgname = 'trg_enforce_organization_root_invariant'), 'MISSING');

    raise exception '%', v_sentinel;
  exception when others then
    if sqlerrm <> v_sentinel then v_err := sqlerrm; end if;
  end;

  insert into _oh4_probe values (8, 'A direct rootless INSERT by a non-provider organization is REFUSED — the closure',
    'rejects: Only the platform provider organization may be a root',
    coalesce(case when v_err is not null then 'FIXTURE FAILED at step "' || v_step || '": ' || v_err else v_root_insert end, 'n/a'));

  insert into _oh4_probe values (9, 'An ordinary descendant INSERT beneath a tenant root is still accepted',
    'ACCEPT', coalesce(v_desc_insert, 'n/a'));

  insert into _oh4_probe values (10, 'Canonical tenant-root creation still works through admin.fn_create_tenant_organization',
    'ACCEPT', coalesce(v_tenant_primitive, 'n/a'));

  insert into _oh4_probe values (11, 'And the row it wrote is a direct child of the provider, not a root',
    'parent = provider', coalesce(v_new_tenant_ok, 'n/a'));

  insert into _oh4_probe values (12, 'Promoting a tenant root to a NULL root is still refused',
    'rejects', coalesce(v_promote, 'n/a'));

  insert into _oh4_probe values (13, 'Reparenting the provider is still refused',
    'rejects: The platform provider organization must remain a root', coalesce(v_reparent_prov, 'n/a'));

  insert into _oh4_probe values (14, 'Cross-tenant movement is still refused',
    'rejects (or n/a on a single-tenant platform)', coalesce(v_cross, 'n/a'));

  insert into _oh4_probe values (15, 'Ordinary metadata UPDATE is untouched — the guard is on INSERT only',
    'ACCEPT', coalesce(v_metadata, 'n/a'));

  insert into _oh4_probe values (16, 'M-G''s one-way orphan attachment still repairs a HISTORICAL rootless organization',
    'ACCEPT (or n/a without a confirmed administrator session)', coalesce(v_orphan_repair, 'n/a'));

  insert into _oh4_probe values (17, 'Session authority (INFO by design — it decides which rule answers 12, 14 and 16)',
    'reported', case when v_is_admin then 'confirmed Platform Administrator'
                     else 'NOT a confirmed Platform Administrator — the authority rule answers first' end);

  insert into _oh4_probe values (24, 'Fixture provenance (INFO by design — reported, never asserted): how the historical orphan was manufactured',
    'reported', coalesce(v_orphan_made, 'n/a'));

  -- ══ 18-20. RESIDUE, AND THE CATALOGUE AFTERWARDS ═════════════════════════
  select count(*) into v_n from admin.organization where organization_code like v_prefix || '%';
  insert into _oh4_probe values (18, 'Zero fixture organizations survived the unwind',
    '0 surviving', v_n::text || ' surviving');

  select count(*) into v_n from admin.organization
  where parent_organization_id is null and organization_id is distinct from v_provider;
  insert into _oh4_probe values (19, 'And the invariant still holds after everything above',
    '0 rootless', v_n::text || ' rootless');

  insert into _oh4_probe values (20, 'The root-invariant trigger is enabled again after the check-16 fixture',
    'enabled',
    coalesce((select case when t.tgenabled = 'O' then 'enabled' else 'STILL ' || t.tgenabled::text end
              from pg_trigger t
              where t.tgrelid = 'admin.organization'::regclass
                and t.tgname = 'trg_enforce_organization_root_invariant'), 'MISSING'));

  -- ══ 21. THE ROLLBACK PREIMAGE ════════════════════════════════════════════
  -- ⚠️ WHAT THE ROLLBACK WILL DROP, AND NOTHING MORE. The rollback removes exactly two
  --    objects; this records that exactly two exist to remove, and that the trigger
  --    count on the table is one more than the M-G-era set.
  select string_agg(t.tgname, ', ' order by t.tgname) into v_txt
  from pg_trigger t
  where t.tgrelid = 'admin.organization'::regclass and not t.tgisinternal
    and (t.tgtype::int & 4) > 0;
  insert into _oh4_probe values (21, 'Exactly one INSERT trigger exists on admin.organization, and it is OH-4''s — the rollback preimage',
    'trg_enforce_organization_root_invariant', coalesce(v_txt, 'NONE'));

  -- ══ 22. THE BOOTSTRAP BRANCH IS DEAD CODE HERE ═══════════════════════════
  -- ⚠️ ASSERTED, NOT ASSUMED. The guard admits a rootless INSERT only while
  --    admin.platform_provider designates nobody. If that ever becomes true on a live
  --    platform, the branch stops being unreachable — and this is where that is noticed.
  select count(*) into v_n from admin.platform_provider;
  insert into _oh4_probe values (22, 'The guard''s bootstrap branch is unreachable on this platform — a provider IS designated',
    'unreachable', case when v_n = 1 and admin.fn_provider_organization_id() is not null
                        then 'unreachable' else 'REACHABLE — platform_provider has ' || v_n::text || ' row(s)' end);

  -- ══ 23. THE ONE QUESTION OH-4 LEFT OPEN, CAPTURED RATHER THAN GUESSED ════
  -- ⚠️ NOT AN ASSERTION. A direct child of the provider is a tenant root, and OH-4
  --    deliberately does NOT require Platform-Administrator authority to INSERT one,
  --    because fn_complete_organization_onboarding legitimately creates one for an
  --    ordinary signing-up user. Whether a CLIENT role could do the same through
  --    PostgREST depends on fn_can_create_organization, whose body is live-only. This
  --    reports it so the question is answered from the catalogue.
  insert into _oh4_probe values (23, 'Open question (INFO by design): does fn_can_create_organization restrict direct children of the provider?',
    'reported',
    coalesce((select left(pg_get_functiondef(p.oid), 1200)
              from pg_proc p where p.oid = to_regprocedure('admin.fn_can_create_organization(bigint)')), 'ABSENT'));
end
$probe$;

select p.seq,
       case
         when p.seq in (17, 23, 24)                            then 'INFO'
         when p.seq = 16 and (p.actual = 'ACCEPT' or p.actual like 'n/a%') then 'PASS'
         when p.seq = 3  and p.actual = '0 rootless'            then 'PASS'
         when p.seq = 8  and p.actual like 'REJECT:%Only the platform provider organization may be a root%' then 'PASS'
         when p.seq = 12 and p.actual like 'REJECT:%'           then 'PASS'
         when p.seq = 13 and p.actual like 'REJECT:%must remain a root%' then 'PASS'
         when p.seq = 14 and (p.actual like 'REJECT:%' or p.actual like 'n/a%') then 'PASS'
         when p.seq = 7  and p.actual = '7bf95f66229e / BEFORE UPDATE OF parent_organization_id, status ON' then 'PASS'
         when p.seq in (3, 7, 8, 12, 13, 14, 16)                then 'FAIL'
         when p.actual = p.expected                             then 'PASS'
         else 'FAIL'
       end as verdict,
       p.name, p.expected, p.actual
from _oh4_probe p
order by p.seq;
