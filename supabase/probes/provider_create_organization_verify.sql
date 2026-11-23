-- ═══════════════════════════════════════════════════════════════════════════════
-- PROBE — OH-1  provider-assisted tenant creation  (20260927201300)
--
-- Run in the Supabase SQL editor. Opens a transaction, performs REAL tenant
-- creations as a REAL Platform Administrator, and ends in ROLLBACK. Nothing it
-- writes survives.
--
-- ⚠️ NO psql META-COMMANDS. No \i, \echo, \pset. Pure SQL.
--
-- ⚠️ THE DB ROLE STAYS postgres; ONLY THE JWT CLAIMS ARE SIMULATED. There is no
--    SET ROLE authenticated anywhere in this file, deliberately — the editor's own
--    session must remain able to read the catalog and roll back. auth.uid() reads
--    the request GUCs, not the session role, so the wrapper still resolves the
--    simulated caller. That also means checks 7-10 test the ACL by asking
--    has_function_privilege, not by attempting a call as each role.
--
-- ⚠️ CHECKS 17-23 RUN INSIDE A PL/pgSQL EXCEPTION BLOCK, WHICH IS A REAL
--    SUBTRANSACTION. plpgsql cannot issue SAVEPOINT / ROLLBACK TO, so the block
--    creates the fixture tenants, captures everything into variables, then raises a
--    sentinel to force the subtransaction to unwind. plpgsql variables are not
--    transactional, so the captured values survive the unwind — and check 23 can
--    then prove the created rows did not. That is the atomicity proof, not an
--    assertion about it.
--
-- Expected: 24 checks, 24 PASS, 0 FAIL.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ── THE PLATFORM ADMINISTRATOR, SIMULATED ────────────────────────────────────
-- The same auth uid used successfully by the live hierarchy probes.
select set_config('request.jwt.claim.sub',  '58470ab5-0c25-45ef-802e-94a71e1b34cd', true);
select set_config('request.jwt.claim.role', 'authenticated',                        true);
-- Local PG fixtures resolve auth.uid() from test.uid rather than from the claim
-- GUCs. Setting it too lets this one file run unchanged in both places; on Supabase
-- test.uid is never read.
select set_config('test.uid',               '58470ab5-0c25-45ef-802e-94a71e1b34cd', true);

create temp table _oh1_probe (seq int, name text, expected text, actual text) on commit drop;

create or replace function pg_temp._oh1_try(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ACCEPT';
exception when others then
  return 'REJECT: ' || sqlerrm;
end $$;

-- Become a given identity for the rest of this transaction, in both conventions.
create or replace function pg_temp._oh1_be(p_uid uuid) returns void language plpgsql as $$
begin
  perform set_config('test.uid', p_uid::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  perform set_config('request.jwt.claim.role', 'authenticated', true);
end $$;

do $probe$
declare
  v_sig       text := 'admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text)';
  v_prim      text := 'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)';
  v_oid       oid;
  v_body      text;
  v_txt       text;
  v_code      text := 'OH1PROBEFIXTURE01';
  v_adm_uid   uuid;
  v_usr_uid   uuid;
  v_provider  bigint;
  v_country   bigint;  v_state bigint;  v_city bigint;
  -- captured inside the subtransaction, read after it unwinds
  v_meta      jsonb;
  v_created   bigint;
  v_parent    bigint;
  v_troot     bigint;
  v_status    boolean;
  v_stored    text;
  v_order     integer;
  v_dup       text;
  v_oa_delta  bigint;
  v_d1_delta  bigint;
  v_sentinel  text := 'OH1_PROBE_FORCED_ROLLBACK';
  v_err       text;
  v_n         integer;
begin
  v_oid := to_regprocedure(v_sig);

  -- ══ 1-6. THE OBJECT AND ITS POSTURE ══════════════════════════════════════
  insert into _oh1_probe values (1, 'The wrapper exists',
    'present', case when v_oid is null then 'ABSENT' else 'present' end);

  insert into _oh1_probe values (2, 'Exactly the nine-argument signature, returning jsonb, and no second overload',
    'exact',
    case when v_oid is null then 'n/a'
         when (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
               where n.nspname = 'admin' and p.proname = 'fn_provider_create_organization') <> 1
           then 'MORE THAN ONE OVERLOAD'
         when (select coalesce(array_to_string(p.proargnames, ','), '') from pg_proc p where p.oid = v_oid)
              <> 'p_organization_code,p_organization_name,p_organization_type,p_country_id,p_state_id,p_city_id,p_time_zone,p_currency_code,p_currency_symbol'
           then 'ARGUMENT NAMES DIFFER'
         when (select p.prorettype from pg_proc p where p.oid = v_oid) <> 'jsonb'::regtype
           then 'DOES NOT RETURN jsonb'
         -- ⚠️ NEITHER `v_oid::text = v_sig` NOR pg_get_function_identity_arguments.
         --    regprocedure renders WITHOUT the schema prefix whenever that schema is
         --    on the search_path, and the identity-arguments text INCLUDES the
         --    argument names — both report a difference that does not exist. The
         --    argument TYPES are compared through regtype, which is stable, and the
         --    names are already compared in the branch above.
         when (select array_to_string(p.proargtypes::oid[]::regtype[], ',')
               from pg_proc p where p.oid = v_oid)
              <> 'text,text,text,bigint,bigint,bigint,text,text,text'
           then 'ARGUMENT TYPES DIFFER: ' ||
                (select array_to_string(p.proargtypes::oid[]::regtype[], ',')
                 from pg_proc p where p.oid = v_oid)
         when (select n.nspname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
               where p.oid = v_oid) <> 'admin'
           then 'NOT IN SCHEMA admin'
         else 'exact' end);

  insert into _oh1_probe values (3, 'Owner is postgres',
    'postgres',
    coalesce((select pg_get_userbyid(p.proowner) from pg_proc p where p.oid = v_oid), 'n/a'));

  insert into _oh1_probe values (4, 'SECURITY DEFINER',
    'definer',
    coalesce((select case when p.prosecdef then 'definer' else 'INVOKER' end from pg_proc p where p.oid = v_oid), 'n/a'));

  insert into _oh1_probe values (5, 'VOLATILE (it creates data)',
    'VOLATILE',
    coalesce((select case p.provolatile when 'v' then 'VOLATILE' when 's' then 'STABLE'
                                        when 'i' then 'IMMUTABLE' end
              from pg_proc p where p.oid = v_oid), 'n/a'));

  insert into _oh1_probe values (6, 'search_path is pinned to admin, pg_temp',
    'pinned',
    coalesce((select case when coalesce(array_to_string(p.proconfig, ','), '') ~ 'search_path=admin, pg_temp'
                          then 'pinned' else 'NOT PINNED: ' || coalesce(array_to_string(p.proconfig, ','), '(none)') end
              from pg_proc p where p.oid = v_oid), 'n/a'));

  -- ══ 7-10. THE ACL ════════════════════════════════════════════════════════
  -- ⚠️ MEASURED WITH has_function_privilege, NOT READ OFF THE proacl STRING. Supabase
  --    hands PUBLIC and service_role EXECUTE at CREATE time with no GRANT statement
  --    anywhere, so "no grant in the migration" proves nothing on its own.
  insert into _oh1_probe values (7, 'PUBLIC cannot execute',
    'false', case when v_oid is null then 'n/a' else has_function_privilege('public', v_oid, 'EXECUTE')::text end);

  insert into _oh1_probe values (8, 'anon cannot execute',
    'false',
    case when v_oid is null then 'n/a'
         when to_regrole('anon') is null then 'n/a — role absent'
         else has_function_privilege('anon', v_oid, 'EXECUTE')::text end);

  insert into _oh1_probe values (9, 'service_role cannot execute',
    'false',
    case when v_oid is null then 'n/a'
         when to_regrole('service_role') is null then 'n/a — role absent'
         else has_function_privilege('service_role', v_oid, 'EXECUTE')::text end);

  insert into _oh1_probe values (10, 'authenticated CAN execute — the one intended grant',
    'true',
    case when v_oid is null then 'n/a'
         when to_regrole('authenticated') is null then 'n/a — role absent'
         else has_function_privilege('authenticated', v_oid, 'EXECUTE')::text end);

  -- ══ 11-14. THE BODY IS A WRAPPER, NOT A SECOND CREATION PATH ═════════════
  -- Comments are stripped first: this body explains at length why it does not
  -- INSERT admin.organization, and an unstripped search would fail on the
  -- explanation rather than on the code.
  select regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                        '--[^' || chr(10) || ']*', ' ', 'g')
    into v_body
  from pg_proc p where p.oid = v_oid;

  insert into _oh1_probe values (11, 'The body calls fn_create_tenant_organization',
    'calls it',
    case when v_body is null then 'n/a'
         when v_body ~ '\mfn_create_tenant_organization\M' then 'calls it' else 'DOES NOT CALL IT' end);

  -- ⚠️ THE CHECK THAT KEEPS OH-1 HONEST. The moment this body writes the table
  --    itself, there are two creation paths again and the canonical one stops being
  --    canonical.
  insert into _oh1_probe values (12, 'The body never writes admin.organization itself',
    'no direct write',
    case when v_body is null then 'n/a'
         when v_body ~* '\minsert\s+into\s+(admin\.)?organization\M' then 'DIRECT INSERT PRESENT'
         when v_body ~* '\mupdate\s+(admin\.)?organization\M'        then 'DIRECT UPDATE PRESENT'
         when v_body ~* '\mdelete\s+from\s+(admin\.)?organization\M' then 'DIRECT DELETE PRESENT'
         else 'no direct write' end);

  insert into _oh1_probe values (13, 'No parent, provider, caller, status or display_order argument',
    'none of them',
    coalesce((select case when coalesce(array_to_string(p.proargnames, ','), '') ~ '\mp_parent|\mp_provider|\mp_user|\mp_caller|\mp_status|\mp_display_order|\mp_application'
                          then 'FORBIDDEN ARGUMENT PRESENT: ' || array_to_string(p.proargnames, ',')
                          else 'none of them' end
              from pg_proc p where p.oid = v_oid), 'n/a'));

  insert into _oh1_probe values (14, 'Authority is derived in the body from fn_is_confirmed_administrator(), and the caller from fn_caller_user_id()',
    'both present',
    case when v_body is null then 'n/a'
         when v_body !~ '\mfn_is_confirmed_administrator\M' then 'NO AUTHORITY CHECK IN THE BODY'
         when v_body !~ '\mfn_caller_user_id\M'             then 'CALLER NOT DERIVED'
         else 'both present' end);

  -- ══ DISCOVERY FOR THE BEHAVIOURAL CHECKS ═════════════════════════════════
  v_adm_uid := nullif(current_setting('request.jwt.claim.sub', true), '')::uuid;
  v_provider := admin.fn_provider_organization_id();

  -- Geography is taken from the provider's own row rather than hardcoded, so the
  -- fixture values are guaranteed to satisfy whatever FKs the live table carries.
  select o.country_id, o.state_id, o.city_id
    into v_country, v_state, v_city
  from admin.organization o where o.organization_id = v_provider;

  -- An ordinary caller: active, and not a confirmed administrator.
  select a.auth_user_id into v_usr_uid
  from admin.app_user a
  where a.status = true
    and a.auth_user_id is not null
    and not admin.fn_user_holds_admin_role(a.user_id)
  order by a.user_id limit 1;

  -- ══ 15. AN ORDINARY AUTHENTICATED CALLER IS REFUSED ══════════════════════
  -- ⚠️ THE CHECK THE WHOLE GRANT DESIGN RESTS ON. EXECUTE is held by `authenticated`,
  --    which is every signed-in user. If this ever ACCEPTs, any customer user can
  --    create tenant organizations on the platform.
  if v_usr_uid is not null then
    perform pg_temp._oh1_be(v_usr_uid);
    insert into _oh1_probe values (15, 'ORDINARY authenticated caller is rejected by the body, despite holding EXECUTE',
      'rejects: Only a confirmed Platform Administrator',
      pg_temp._oh1_try(format(
        'select admin.fn_provider_create_organization(%L,%L,%L,%s,%s,%s,%L,%L,%L)',
        v_code || 'X', 'Ordinary Attempt', 'OPERATING_ENTITY',
        coalesce(v_country::text,'null'), coalesce(v_state::text,'null'), coalesce(v_city::text,'null'),
        'America/Chicago', 'USD', '$')));
    perform pg_temp._oh1_be(v_adm_uid);
  else
    insert into _oh1_probe values (15, 'ORDINARY authenticated caller is rejected by the body, despite holding EXECUTE',
      'rejects: Only a confirmed Platform Administrator', 'n/a — no ordinary active app_user found');
  end if;

  insert into _oh1_probe values (16, 'The simulated caller IS a confirmed Platform Administrator (or checks 17-23 measure the wrong branch)',
    'yes', case when admin.fn_is_confirmed_administrator() then 'yes' else 'NO — the JWT sub at the top of this file is not an administrator here' end);

  -- ══ 17-23. THE CREATION PATH, INSIDE A SUBTRANSACTION ════════════════════
  begin
    v_meta := admin.fn_provider_create_organization(
                v_code, '  Oh1 Probe Fixture  ', 'OPERATING_ENTITY',
                v_country, v_state, v_city, 'America/Chicago', 'USD', '$');

    v_created := (v_meta ->> 'organization_id')::bigint;

    select o.parent_organization_id, o.status, o.organization_code, o.display_order,
           admin.fn_tenant_root_organization_id(o.organization_id)
      into v_parent, v_status, v_stored, v_order, v_troot
    from admin.organization o where o.organization_id = v_created;

    -- the duplicate must be refused by the primitive, not by this wrapper
    v_dup := pg_temp._oh1_try(format(
      'select admin.fn_provider_create_organization(%L,%L,%L,%s,%s,%s,%L,%L,%L)',
      lower(v_code), 'Duplicate Attempt', 'OPERATING_ENTITY',
      coalesce(v_country::text,'null'), coalesce(v_state::text,'null'), coalesce(v_city::text,'null'),
      'America/Chicago', 'USD', '$'));

    -- nothing was provisioned and no D1 row moved
    select count(*) into v_oa_delta from admin.organization_application where organization_id = v_created;
    select (select count(*) from admin.user_organization where organization_id = v_created)
         + (select count(*) from admin.user_role      where organization_id = v_created)
         + (select count(*) from admin.organization_role where organization_id = v_created)
      into v_d1_delta;

    -- ⚠️ FORCE THE SUBTRANSACTION TO UNWIND. Everything above is captured in
    --    variables, which survive; the rows do not. Check 23 measures that.
    raise exception '%', v_sentinel;
  exception when others then
    if sqlerrm <> v_sentinel then
      v_err := sqlerrm;
    end if;
  end;

  insert into _oh1_probe values (17, 'A confirmed Platform Administrator CAN create a tenant',
    'created',
    case when v_err is not null then 'REJECTED: ' || v_err
         when v_created is null then 'NO ORGANIZATION RETURNED'
         else 'created' end);

  insert into _oh1_probe values (18, 'The created tenant is canonical: parent = provider, tenant root = itself, active, code normalized, display_order its own',
    'canonical',
    case when v_created is null then 'n/a'
         when v_parent is distinct from v_provider
           then format('PARENT IS %s, PROVIDER IS %s', coalesce(v_parent::text,'NULL'), v_provider)
         when v_troot is distinct from v_created
           then format('TENANT ROOT RESOLVES TO %s, NOT ITSELF (%s)', coalesce(v_troot::text,'NULL'), v_created)
         when v_status is distinct from true then 'STATUS IS NOT TRUE'
         when v_stored is distinct from upper(btrim(v_code))
           then format('CODE STORED AS %L, NOT NORMALIZED', v_stored)
         when v_order is null then 'NO DISPLAY ORDER'
         else 'canonical' end);

  insert into _oh1_probe values (19, 'display_order does not collide with the provider''s existing children',
    'no collision',
    case when v_created is null then 'n/a'
         when exists (select 1 from admin.organization o
                      where o.parent_organization_id = v_provider
                        and o.display_order = v_order
                        and o.organization_id <> v_created)
           then format('COLLIDES at display_order %s', v_order)
         else 'no collision' end);

  insert into _oh1_probe values (20, 'A duplicate code is refused — by the primitive, which remains the authority for it',
    'rejects: already in use',
    coalesce(v_dup, 'n/a'));

  insert into _oh1_probe values (21, 'No application provisioning happened for the new tenant',
    '0 rows', coalesce(v_oa_delta::text, 'n/a') || ' rows');

  insert into _oh1_probe values (22, 'No D1-owned membership, role or organization_role row was created for it',
    '0 rows', coalesce(v_d1_delta::text, 'n/a') || ' rows');

  -- ⚠️ THE ATOMICITY PROOF. The subtransaction above unwound; if the fixture rows
  --    are still here, a creation path escaped the transaction boundary.
  select count(*) into v_n from admin.organization
  where organization_code in (upper(btrim(v_code)), upper(btrim(v_code)) || 'X');
  insert into _oh1_probe values (23, 'Rolling the subtransaction back left ZERO fixture organizations behind',
    '0 surviving', v_n::text || ' surviving');

  -- ══ 24. EVERYTHING UPSTREAM IS INTACT ════════════════════════════════════
  -- ⚠️ THE PRIMITIVE IS PINNED; the other consumers are checked against their
  --    REVIEWED SET rather than one hash, so a planned downstream change does not
  --    turn this probe red for the wrong reason.
  insert into _oh1_probe values (24, 'M-A through M-H1 objects are intact and the primitive is still closed to every client role',
    'intact',
    coalesce(
      (select string_agg(msg, '; ') from (
        select case
          when to_regprocedure(v_prim) is null then 'PRIMITIVE ABSENT'
          when left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_prim)), chr(13) || chr(10), chr(10)),
                                chr(13), chr(10))), 12) <> '8f7848141f6e' then 'PRIMITIVE MOVED'
          when has_function_privilege('public', to_regprocedure(v_prim), 'EXECUTE')
            or (to_regrole('anon') is not null and has_function_privilege('anon', to_regprocedure(v_prim), 'EXECUTE'))
            or (to_regrole('authenticated') is not null and has_function_privilege('authenticated', to_regprocedure(v_prim), 'EXECUTE'))
            or (to_regrole('service_role') is not null and has_function_privilege('service_role', to_regprocedure(v_prim), 'EXECUTE'))
            then 'PRIMITIVE IS NO LONGER CLOSED TO CLIENT ROLES'
          end as msg
        union all
        select e.sig || ' moved'
        from (values ('admin.fn_tenant_root_organization_id(bigint)', 'c18594894495'),
                     ('admin.fn_protect_organization_hierarchy()',    '7bf95f66229e'),
                     ('admin.fn_effective_organization_application(bigint,bigint)', '24f5040133fb')) e(sig, h)
        where to_regprocedure(e.sig) is null
           or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), chr(13) || chr(10), chr(10)),
                               chr(13), chr(10))), 12) is distinct from e.h
        union all
        select 'fn_switch_application is an unreviewed body'
        where coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_switch_application(bigint)')), chr(13) || chr(10), chr(10)),
                                        chr(13), chr(10))), 12), 'ABSENT')
              not in ('7b900266c814', 'e0ede75e048b')
        union all
        select 'the organization RLS policy count is ' || (select count(*)::text from pg_policy where polrelid = 'admin.organization'::regclass) || ', not 4'
        where (select count(*) from pg_policy where polrelid = 'admin.organization'::regclass) <> 4
        union all
        select 'a NULL-parent organization other than the provider exists'
        where exists (select 1 from admin.organization
                      where parent_organization_id is null
                        and organization_id is distinct from admin.fn_provider_organization_id())
      ) x where msg is not null),
      'intact'));
end
$probe$;

select p.seq,
       case when p.actual = p.expected then 'PASS'
            when p.actual like 'n/a%' then 'INFO'
            when p.expected like 'rejects: %'
             and p.actual like 'REJECT%'
             and position(substring(p.expected from 10) in p.actual) > 0 then 'PASS'
            else 'FAIL' end as verdict,
       p.name as check, p.expected, p.actual
from _oh1_probe p order by p.seq;

rollback;
