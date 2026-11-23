-- ═══════════════════════════════════════════════════════════════════════════════
-- PROBE — M-H  organization application entitlement (20260927201100)
--
-- READ-ONLY. Every row it writes and every provisioning change it makes happens
-- inside one transaction that ends in ROLLBACK. Check 34 proves the table came out
-- byte-identical.
--
-- ⚠️ IT RUNS AS postgres, NOT AS A CLIENT ROLE, AND THAT IS DELIBERATE. M-H is a
--    STRUCTURAL slice: the trigger never inspects the caller, so there is no actor
--    whose identity would change any answer here. Running as the table owner also
--    proves the guard applies to an RLS-exempt writer — which is exactly the class
--    of writer a policy cannot reach, and the reason this is a trigger at all.
--
--    \i supabase/probes/organization_application_entitlement_verify.sql
--
-- ⚠️ ORGANIZATIONS AND APPLICATIONS ARE DISCOVERED, NOT HARDCODED. The probe finds
--    the provider through admin.fn_provider_organization_id(), a tenant root with an
--    active entitlement, a second tenant root, and a descendant of the first, then
--    reports what it could not find rather than silently skipping a check.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

create temp table _mh_probe (seq int, name text, expected text, actual text) on commit drop;

create temp table _mh_probe_rows_before on commit drop as
select organization_id, application_id, status, is_default from admin.organization_application;

create or replace function pg_temp._mh_try(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ACCEPT';
exception when others then
  return 'REJECT: ' || sqlerrm;
end $$;

do $$
declare
  v_eff      text := 'admin.fn_effective_organization_application(bigint,bigint)';
  v_grd      text := 'admin.fn_protect_organization_application_scope()';
  v_provider bigint;
  v_rootA    bigint;   -- a tenant root with at least one active entitlement
  v_appA     bigint;   -- that entitlement
  v_rootB    bigint;   -- a different tenant root
  v_appB     bigint;   -- an application rootB holds that rootA does not
  v_childA   bigint;   -- a descendant of rootA
  v_dormant  bigint;   -- a globally inactive application
  v_noncanon bigint;   -- an organization outside the canonical hierarchy
  v_txt      text;
  v_n        integer;
begin
  v_provider := admin.fn_provider_organization_id();

  select oa.organization_id, oa.application_id into v_rootA, v_appA
  from admin.organization_application oa
  join admin.organization o on o.organization_id = oa.organization_id
  join admin.application  a on a.application_id  = oa.application_id
  where oa.status = true and o.status = true and a.status = true
    and o.organization_id <> v_provider
    and admin.fn_tenant_root_organization_id(o.organization_id) = o.organization_id
  order by oa.organization_id, oa.application_id limit 1;

  select o.organization_id into v_childA
  from admin.organization o
  where o.status = true
    and admin.fn_tenant_root_organization_id(o.organization_id) = v_rootA
    and o.organization_id <> v_rootA
  order by o.organization_id limit 1;

  select oa.organization_id, oa.application_id into v_rootB, v_appB
  from admin.organization_application oa
  join admin.organization o on o.organization_id = oa.organization_id
  join admin.application  a on a.application_id  = oa.application_id
  where oa.status = true and o.status = true and a.status = true
    and o.organization_id <> v_provider and o.organization_id <> v_rootA
    and admin.fn_tenant_root_organization_id(o.organization_id) = o.organization_id
    and not exists (select 1 from admin.organization_application r
                    where r.organization_id = v_rootA and r.application_id = oa.application_id and r.status = true)
  order by oa.organization_id, oa.application_id limit 1;

  select a.application_id into v_dormant from admin.application a where a.status = false
  order by a.application_id limit 1;

  select o.organization_id into v_noncanon from admin.organization o
  where o.organization_id <> v_provider
    and admin.fn_tenant_root_organization_id(o.organization_id) is null
  order by o.organization_id limit 1;

  -- ⚠️ IF THERE IS NONE, THE PROBE MAKES ONE RATHER THAN SKIPPING THE CHECK. A
  --    healthy database has zero organizations outside the canonical hierarchy —
  --    which would leave the fail-closed rule untested exactly where it matters
  --    most. M-G closed this on UPDATE, not on INSERT, so a rootless organization
  --    is still insertable; it is removed again in the undo block below.
  if v_noncanon is null then
    insert into admin.organization (
        country_id,
        organization_code,
        organization_name,
        state_id,
        city_id,
        time_zone,
        currency_code,
        currency_symbol,
        status,
        display_order,
        organization_type,
        parent_organization_id
    )
    select
        src.country_id,
        'MH_PROBE_ORPHAN',
        'M-H probe orphan',
        src.state_id,
        src.city_id,
        src.time_zone,
        src.currency_code,
        src.currency_symbol,
        true,
        999999,
        coalesce(src.organization_type, 'OPERATING_ENTITY'),
        null
    from admin.organization src
    where src.organization_id <> admin.fn_provider_organization_id()
      and admin.fn_tenant_root_organization_id(src.organization_id)
          = src.organization_id
      and src.status = true
    order by src.organization_id
    limit 1
    returning organization_id into v_noncanon;
  end if;

  -- ── 1-3. THE PROBE HAS SOMETHING TO TEST ─────────────────────────────────
  -- ⚠️ STATED, NOT ASSUMED. Without a tenant root, a descendant and a second tenant,
  --    the ceiling checks below would all pass vacuously.
  insert into _mh_probe values (1, 'Fixture discovery: provider, an entitled tenant root, and a descendant of it',
    'all found',
    case when v_provider is null then 'NO PROVIDER — fn_provider_organization_id() returned NULL'
         when v_rootA   is null then 'NO ENTITLED TENANT ROOT — checks 12-30 would be vacuous'
         when v_childA  is null then 'NO DESCENDANT of tenant root ' || v_rootA || ' — the ceiling checks would be vacuous'
         else 'all found' end);

  insert into _mh_probe values (2, 'Fixture discovery: a SECOND tenant root holding an application the first does not (cross-tenant check)',
    'found',
    case when v_rootB is null then 'NOT FOUND — check 20 will be skipped' else 'found' end);

  insert into _mh_probe values (3, 'Fixture discovery: a globally inactive application, and a non-canonical organization',
    'both found',
    concat_ws(', ',
      case when v_dormant  is null then 'NO INACTIVE APPLICATION — checks 21-23 skipped' end,
      case when v_noncanon is null then 'NO NON-CANONICAL ORGANIZATION could be found or created — check 24 skipped' end,
      case when v_dormant is not null and v_noncanon is not null then 'both found' end));

  -- ── 4-9. OBJECT EXISTENCE AND POSTURE ────────────────────────────────────
  insert into _mh_probe values (4, 'Effective-entitlement helper exists, STABLE SECURITY DEFINER, owner postgres, pinned search_path, returns boolean',
    'yes',
    coalesce((select case when p.prosecdef and p.provolatile = 's'
                            and pg_get_userbyid(p.proowner) = 'postgres'
                            and coalesce(array_to_string(p.proconfig, ','), '') = 'search_path=admin, pg_temp'
                            and p.prorettype = 'boolean'::regtype
                       then 'yes' else 'NO' end
              from pg_proc p where p.oid = to_regprocedure(v_eff)), 'ABSENT'));

  insert into _mh_probe values (5, 'Structural guard exists, SECURITY DEFINER, owner postgres, pinned search_path, returns trigger',
    'yes',
    coalesce((select case when p.prosecdef and pg_get_userbyid(p.proowner) = 'postgres'
                            and coalesce(array_to_string(p.proconfig, ','), '') = 'search_path=admin, pg_temp'
                            and p.prorettype = 'trigger'::regtype
                       then 'yes' else 'NO' end
              from pg_proc p where p.oid = to_regprocedure(v_grd)), 'ABSENT'));

  insert into _mh_probe values (6, 'Both M-H functions are closed to PUBLIC, anon, authenticated and service_role',
    'closed',
    coalesce((select string_agg(distinct s.sig || ' open to ' || r.role, '; ')
              from (values (v_eff),(v_grd)) s(sig)
              cross join (values ('public'),('anon'),('authenticated'),('service_role')) r(role)
              where has_function_privilege(r.role, s.sig, 'EXECUTE')), 'closed'));

  -- ⚠️ THE GUARD MUST CONTAIN NO ACTOR PREDICATE. Comment-stripped, so the paragraph
  --    explaining why it must not is not mistaken for one. Onboarding provisions a
  --    new tenant as a definer routine before its caller holds any role; an actor
  --    check here would break signup platform-wide.
  insert into _mh_probe values (7, 'The structural guard inspects NO actor: no role predicate, no auth.uid(), no current_user',
    'structural only',
    coalesce((select case when regexp_replace(regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
                            ~ '\m(fn_is_confirmed_administrator|fn_can_access_organization|fn_has_any_interface_privilege|fn_caller_user_id|current_user|session_user)\M|auth\.uid\(\)'
                       then 'ACTOR PREDICATE PRESENT' else 'structural only' end
              from pg_proc p where p.oid = to_regprocedure(v_grd)), 'ABSENT'));

  insert into _mh_probe values (8, 'The trigger is attached BEFORE INSERT OR UPDATE, FOR EACH ROW, and is the only trigger on the table',
    'attached, 1 trigger',
    coalesce((select case when count(*) <> 1 then count(*)::text || ' triggers on the table'
                          when bool_and(pg_get_triggerdef(t.oid) ~ 'BEFORE INSERT OR UPDATE ON admin\.organization_application'
                                    and pg_get_triggerdef(t.oid) ~ 'FOR EACH ROW EXECUTE FUNCTION admin\.fn_protect_organization_application_scope\(\)'
                                    and t.tgenabled = 'O')
                       then 'attached, 1 trigger' else 'WRONG SHAPE OR DISABLED' end
              from pg_trigger t
              where t.tgrelid = 'admin.organization_application'::regclass and not t.tgisinternal), 'NO TRIGGER'));

  -- ⚠️ EXACTLY THOSE TWO COLUMNS, VALID, NON-PARTIAL, NON-EXPRESSION. A partial or
  --    three-column unique index would satisfy a looser check and guarantee nothing.
  insert into _mh_probe values (9, 'A valid, non-partial unique index covers exactly (organization_id, application_id)',
    'yes',
    case when exists (
      select 1 from pg_index x
      join pg_class i on i.oid = x.indexrelid
      join lateral (select array_agg(a.attname::text order by k.ord) as key_cols
                    from unnest(x.indkey) with ordinality as k(attnum, ord)
                    join pg_attribute a on a.attrelid = x.indrelid and a.attnum = k.attnum) c on true
      where x.indrelid = 'admin.organization_application'::regclass
        and i.relname = 'uq_organization_application_organization_application'
        and x.indisunique and x.indisvalid and x.indpred is null and x.indexprs is null
        and c.key_cols = array['organization_id','application_id'])
    then 'yes' else 'NO' end);

  -- ── 10-11. EXISTING DATA IS STILL VALID ──────────────────────────────────
  insert into _mh_probe values (10, 'Every existing ACTIVE row still satisfies the rule M-H now enforces',
    '0 violations',
    (select count(*)::text || ' violations'
     from admin.organization_application oa
     join admin.organization o on o.organization_id = oa.organization_id
     where oa.status = true
       and o.organization_id <> v_provider
       and admin.fn_tenant_root_organization_id(o.organization_id) is not null
       and admin.fn_tenant_root_organization_id(o.organization_id) <> o.organization_id
       and not exists (select 1 from admin.organization_application r
                       where r.organization_id = admin.fn_tenant_root_organization_id(o.organization_id)
                         and r.application_id = oa.application_id and r.status = true)));

  insert into _mh_probe values (11, 'No duplicate (organization_id, application_id) pairs exist',
    '0',
    (select count(*)::text from (select 1 from admin.organization_application
                                 group by organization_id, application_id having count(*) > 1) d));

  -- ── 12-16. EFFECTIVE ENTITLEMENT, THE HAPPY PATHS ────────────────────────
  insert into _mh_probe values (12, 'Provider: an active row on an active application is effective',
    'true',
    coalesce((select admin.fn_effective_organization_application(oa.organization_id, oa.application_id)::text
              from admin.organization_application oa
              join admin.application a on a.application_id = oa.application_id
              where oa.organization_id = v_provider and oa.status = true and a.status = true
              limit 1), 'n/a — the provider holds no active row'));

  insert into _mh_probe values (13, 'Tenant root: its own active row is effective, with no ceiling above it',
    'true', coalesce(admin.fn_effective_organization_application(v_rootA, v_appA)::text, 'NULL'));

  -- The descendant needs a raw row of its own before its entitlement can be tested.
  if v_childA is not null then
    insert into admin.organization_application (organization_id, application_id, status)
    values (v_childA, v_appA, true)
    on conflict (organization_id, application_id) do update set status = true;
  end if;

  insert into _mh_probe values (14, 'Descendant INSIDE the tenant ceiling is accepted and effective',
    'true', coalesce(admin.fn_effective_organization_application(v_childA, v_appA)::text, 'NULL'));

  insert into _mh_probe values (15, 'Descendant with NO raw row of its own is not effective, however entitled its tenant root is',
    'false',
    coalesce((select admin.fn_effective_organization_application(v_childA, a.application_id)::text
              from admin.application a
              where a.status = true
                and not exists (select 1 from admin.organization_application oa
                                where oa.organization_id = v_childA and oa.application_id = a.application_id)
              order by a.application_id limit 1), 'n/a — no unprovisioned active application to test'));

  insert into _mh_probe values (16, 'NULL inputs fail closed',
    'false / false',
    admin.fn_effective_organization_application(null, v_appA)::text || ' / ' ||
    admin.fn_effective_organization_application(v_childA, null)::text);

  -- ── 17-19. REVOCATION: RAW SURVIVES, EFFECTIVE DIES, RESTORE REVIVES ─────
  -- ⚠️ THE HEART OF THE SLICE. Three facts measured in sequence inside one
  --    transaction: the root is revoked, the descendant's row is STILL PHYSICALLY
  --    PRESENT AND ACTIVE, and its effective entitlement is nevertheless false.
  update admin.organization_application set status = false
  where organization_id = v_rootA and application_id = v_appA;

  insert into _mh_probe values (17, 'REVOCATION: a tenant root may be revoked even while active descendant rows exist',
    'ACCEPT', case when exists (select 1 from admin.organization_application
                                where organization_id = v_rootA and application_id = v_appA and status = false)
                   then 'ACCEPT' else 'the revocation did not take effect' end);

  insert into _mh_probe values (18, 'RAW SURVIVES, EFFECTIVE DIES: the descendant row is still present and active, but no longer effective',
    'raw active=true, effective=false',
    'raw active=' || coalesce((select oa.status::text from admin.organization_application oa
                               where oa.organization_id = v_childA and oa.application_id = v_appA), 'ROW GONE')
      || ', effective=' || coalesce(admin.fn_effective_organization_application(v_childA, v_appA)::text, 'NULL'));

  update admin.organization_application set status = true
  where organization_id = v_rootA and application_id = v_appA;

  insert into _mh_probe values (19, 'Restoring the tenant root restores descendant effective entitlement immediately',
    'true', coalesce(admin.fn_effective_organization_application(v_childA, v_appA)::text, 'NULL'));

  -- ── 20. CROSS-TENANT ─────────────────────────────────────────────────────
  -- ⚠️ THE CEILING IS READ FROM THE ROW'S OWN STRUCTURAL TENANT ROOT, never passed
  --    in, so a cross-tenant grant has no expression in this design. This check
  --    proves the consequence: an application only tenant B holds cannot be
  --    activated on a descendant of tenant A.
  insert into _mh_probe values (20, 'CROSS-TENANT: an application only the OTHER tenant root holds cannot be activated on this tenant''s descendant',
    'rejects: not within the entitlement of tenant root',
    case when v_rootB is null or v_childA is null then 'n/a — no second entitled tenant root'
         else pg_temp._mh_try(format(
           'insert into admin.organization_application (organization_id, application_id, status) values (%s, %s, true)',
           v_childA, v_appB)) end);

  -- ── 21-23. GLOBALLY INACTIVE APPLICATION ─────────────────────────────────
  insert into _mh_probe values (21, 'A globally inactive application cannot be ACTIVELY provisioned',
    'rejects: not active platform-wide',
    case when v_dormant is null then 'n/a'
         else pg_temp._mh_try(format(
           'insert into admin.organization_application (organization_id, application_id, status) values (%s, %s, true)',
           v_rootA, v_dormant)) end);

  -- ⚠️ INACTIVE ROWS REMAIN WRITABLE ON PURPOSE. They are historical configuration
  --    and grant nothing; refusing them would make a retired application's records
  --    uneditable.
  insert into _mh_probe values (22, 'An INACTIVE row for a globally inactive application is still allowed (history, not entitlement)',
    'ACCEPT',
    case when v_dormant is null then 'n/a'
         else pg_temp._mh_try(format(
           'insert into admin.organization_application (organization_id, application_id, status) values (%s, %s, false)',
           v_rootA, v_dormant)) end);

  insert into _mh_probe values (23, 'A globally inactive application is never effective, even where a row exists',
    'false',
    case when v_dormant is null then 'n/a'
         else coalesce(admin.fn_effective_organization_application(v_rootA, v_dormant)::text, 'NULL') end);

  -- ── 24. NON-CANONICAL ORGANIZATIONS FAIL CLOSED ──────────────────────────
  insert into _mh_probe values (24, 'An organization outside the canonical hierarchy is refused, and is never effective',
    'rejects: not connected to the canonical provider hierarchy',
    case when v_noncanon is null then 'n/a — every organization is canonical here'
         else pg_temp._mh_try(format(
           'insert into admin.organization_application (organization_id, application_id, status) values (%s, %s, true)',
           v_noncanon, v_appA)) end);

  -- ── 25-27. ACTIVATION TRANSITIONS ────────────────────────────────────────
  -- ⚠️ THE RULE BITES ON ENTERING ACTIVE, NOT ON EVERY TOUCH. 25 proves an
  --    out-of-ceiling row cannot be switched on; 26 proves housekeeping on an
  --    already-active row is not re-validated, which is what keeps tenant-root
  --    revocation from bricking the descendants it deliberately leaves behind.
  insert into _mh_probe values (25, 'ACTIVATION: an out-of-ceiling descendant row cannot be switched from inactive to active',
    'rejects: not within the entitlement of tenant root',
    case when v_rootB is null or v_childA is null then 'n/a'
         else pg_temp._mh_try(format(
           'insert into admin.organization_application (organization_id, application_id, status) values (%s, %s, false); '
           || 'update admin.organization_application set status = true where organization_id = %s and application_id = %s',
           v_childA, v_appB, v_childA, v_appB)) end);

  insert into _mh_probe values (26, 'HOUSEKEEPING: an already-active grandfathered descendant row can still be updated after its root is revoked',
    'ACCEPT',
    pg_temp._mh_try(format(
      'update admin.organization_application set status = false where organization_id = %s and application_id = %s; '
      || 'update admin.organization_application set is_default = not is_default where organization_id = %s and application_id = %s',
      v_rootA, v_appA, v_childA, v_appA)));

  -- put the root back for the remaining checks
  update admin.organization_application set status = true
  where organization_id = v_rootA and application_id = v_appA;

  insert into _mh_probe values (27, 'DUPLICATE: a second row for the same (organization, application) is rejected by the unique guarantee',
    'rejects: duplicate key value',
    pg_temp._mh_try(format(
      'insert into admin.organization_application (organization_id, application_id, status) values (%s, %s, true)',
      v_rootA, v_appA)));

  -- ── 28-32. NOTHING ELSE MOVED ────────────────────────────────────────────
  insert into _mh_probe values (28, 'M-F/M-G hierarchy protections are intact',
    '0 moved',
    coalesce((select string_agg(e.sig || ' is ' || coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT'), '; ' order by e.sig)
              from (values ('admin.fn_protect_organization_hierarchy()',    '7bf95f66229e'),
                           ('admin.fn_tenant_root_organization_id(bigint)', 'c18594894495'),
                           ('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)', '8f7848141f6e')) e(sig, h)
              where to_regprocedure(e.sig) is null
                 or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) is distinct from e.h), '0 moved'));

  insert into _mh_probe values (29, 'The provider resolver is unchanged and still private to postgres',
    'closed',
    case when has_function_privilege('public',       'admin.fn_provider_organization_id()', 'EXECUTE')
           or has_function_privilege('anon',          'admin.fn_provider_organization_id()', 'EXECUTE')
           or has_function_privilege('authenticated', 'admin.fn_provider_organization_id()', 'EXECUTE')
           or has_function_privilege('service_role',  'admin.fn_provider_organization_id()', 'EXECUTE')
         then 'OPEN to a client role' else 'closed' end);

  -- ⚠️ M-H MUST NOT HAVE TOUCHED THE EXACT-MATCH PRIMITIVES OR ACTOR AUTHORIZATION.
  insert into _mh_probe values (30, 'The exact-match primitives M-H deliberately leaves alone are still present',
    'present',
    coalesce((select string_agg(e.sig || ' ABSENT', '; ' order by e.sig)
              from (values ('admin.fn_switch_application(bigint)'),
                           ('admin.fn_save_organization_application(uuid,bigint,bigint,boolean,boolean,timestamp with time zone,jsonb)')) e(sig)
              where to_regprocedure(e.sig) is null), 'present'));

  insert into _mh_probe values (31, 'The four RLS policies on admin.organization_application are still in place, RLS still enabled',
    '4 policies, rls enabled',
    (select count(*)::text from pg_policy where polrelid = 'admin.organization_application'::regclass)
      || ' policies, rls ' || case when (select relrowsecurity from pg_class where oid = 'admin.organization_application'::regclass)
                                   then 'enabled' else 'DISABLED' end);

  insert into _mh_probe values (32, 'No function in admin is PUBLIC-executable (the M-D posture survived two new functions)',
    '0', (select count(*)::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'admin' and p.prokind = 'f' and has_function_privilege('public', p.oid, 'EXECUTE')));

  -- ⚠️ D1 OWNS THIS FUNCTION. M-H changes no identity object, so it must still be one
  --    of the reviewed bodies — not pinned to one, because D1 legitimately revises it.
  select coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])')), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT')
    into v_txt;
  insert into _mh_probe values (33, 'The D1-owned onboarding function is a reviewed body (M-H changes no D1 object)',
    'a reviewed body',
    case when v_txt in ('18af20d6fd92','223234b33db3','ddd7e8f5f322')
         then 'a reviewed body — ' || v_txt else 'UNREVIEWED: ' || v_txt end);

  -- ── 34-35. THIS PROBE CHANGED NOTHING, AND IS NOT VACUOUS ────────────────
  -- (34 is evaluated after the writes above are rolled back to this savepoint.)
  insert into _mh_probe values (35, 'Counterfactual: an ordinary write DOES succeed in this session',
    'ACCEPT',
    pg_temp._mh_try(format(
      'update admin.organization_application set is_default = is_default where organization_id = %s and application_id = %s',
      v_rootA, v_appA)));

  -- ══ THE PROBE UNDOES ITS OWN WRITES ══════════════════════════════════════
  -- ⚠️ EXPLICITLY, NOT BY RELYING ON THE CLOSING ROLLBACK. The rollback does discard
  --    everything, but a check that only passes because of it proves nothing about
  --    the probe's own discipline — and an earlier draft of this file reported
  --    "3 differences" because it compared BEFORE undoing. Rows the probe added are
  --    deleted; rows it touched are restored from the PART 0 snapshot. Check 34 then
  --    measures whether that actually worked.
  delete from admin.organization_application oa
  where not exists (select 1 from _mh_probe_rows_before b
                    where b.organization_id = oa.organization_id
                      and b.application_id  = oa.application_id);

  update admin.organization_application oa
  set status = b.status, is_default = b.is_default
  from _mh_probe_rows_before b
  where b.organization_id = oa.organization_id
    and b.application_id  = oa.application_id
    and (oa.status is distinct from b.status or oa.is_default is distinct from b.is_default);

  delete from admin.organization where organization_code = 'MH_PROBE_ORPHAN';

  insert into _mh_probe values (34, 'The probe undid every provisioning change it made, before the closing rollback',
    '0 differences',
    (select count(*)::text || ' differences' from (
       (select organization_id, application_id, status, is_default from admin.organization_application
        except all select organization_id, application_id, status, is_default from _mh_probe_rows_before)
       union all
       (select organization_id, application_id, status, is_default from _mh_probe_rows_before
        except all select organization_id, application_id, status, is_default from admin.organization_application)) d));
end $$;

select p.seq,
       case when p.actual = p.expected then 'PASS'
            when p.actual like 'n/a%' then 'INFO'
            -- Discovery checks 2 and 3 report what the database could not offer.
            -- That is a coverage gap to read, not a defect to fail on - but checks
            -- that were skipped as a result say so in their own row.
            when p.seq in (2, 3) then 'INFO'
            when p.expected = 'a reviewed body' and p.actual like 'a reviewed body%' then 'PASS'
            when p.expected like 'rejects: %'
             and p.actual like 'REJECT%'
             and position(substring(p.expected from 10) in p.actual) > 0 then 'PASS'
            else 'FAIL' end as verdict,
       p.name as check, p.expected, p.actual
from _mh_probe p order by p.seq;

rollback;
