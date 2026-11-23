-- ═══════════════════════════════════════════════════════════════════════════════
-- PROBE — M-H1  switch application: effective entitlement (20260927201200)
--
-- READ-ONLY. It performs real switches and real entitlement changes inside one
-- transaction that ends in ROLLBACK, and undoes its own writes before check 30
-- measures whether it did.
--
-- ⚠️ IT EXERCISES BOTH AUTHORIZATION PATHS IN ONE RUN by setting the session
--    identity itself — `test.uid` for the local fixture and `request.jwt.claims`
--    for Supabase, both LOCAL to this transaction. That matters because
--    fn_switch_application has two branches that answer completely differently:
--    a confirmed Platform Administrator is held to a ROOT-only CEILING, and
--    everyone else to the role/application intersection. A probe run under one
--    identity would leave the other branch untested.
--
--    \i supabase/probes/switch_application_effective_entitlement_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

create temp table _mh1_probe (seq numeric(4,1), name text, expected text, actual text) on commit drop;
create temp table _mh1_ctx_before on commit drop as
  select user_id, active_organization_id, active_application_id from admin.user_context;
create temp table _mh1_oa_before on commit drop as
  select organization_id, application_id, status from admin.organization_application;
create temp table _mh1_app_before on commit drop as
  select application_id, status from admin.application;
-- Provisioning rows the probe INSERTS itself (check 21 needs a non-ROOT application to
-- attempt). Restoring a status cannot undo an insert, so they are deleted by name.
create temp table _mh1_seeded (organization_id bigint, application_id bigint) on commit drop;

create or replace function pg_temp._mh1_try(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ACCEPT';
exception when others then
  return 'REJECT: ' || sqlerrm;
end $$;

-- Become a given identity for the rest of this transaction. Sets both conventions so
-- the same file runs locally and on Supabase.
create or replace function pg_temp._mh1_be(p_uid uuid) returns void language plpgsql as $$
begin
  perform set_config('test.uid', p_uid::text, true);
  perform set_config('request.jwt.claims',
                     json_build_object('sub', p_uid::text, 'role', 'authenticated')::text, true);
end $$;

do $$
declare
  v_sig      text := 'admin.fn_switch_application(bigint)';
  v_eff      text := 'admin.fn_effective_organization_application(bigint,bigint)';
  v_body     text;
  v_user_uid uuid;   v_user_id bigint;   v_org  bigint;  v_root bigint;  v_app bigint;
  v_adm_uid  uuid;   v_adm_id  bigint;   v_aorg bigint;  v_root_app bigint;
  v_other    bigint;   v_aroot   bigint;
  v_n        integer;
begin
  -- ── DISCOVERY ────────────────────────────────────────────────────────────
  -- An ordinary user: active, not an administrator, with an active organization and
  -- a role carrying at least one application that organization holds.
  select a.auth_user_id, a.user_id, uc.active_organization_id
    into v_user_uid, v_user_id, v_org
  from admin.app_user a
  join admin.user_context uc on uc.user_id = a.user_id and uc.active_organization_id is not null
  where a.status = true and not admin.fn_user_holds_admin_role(a.user_id)
    and exists (select 1 from admin.user_role ur
                join admin.organization_role orole
                  on orole.organization_id = uc.active_organization_id and orole.role_id = ur.role_id and orole.status = true
                join admin.role_application ra on ra.role_id = ur.role_id and ra.status = true
                join admin.organization_application oa
                  on oa.organization_id = uc.active_organization_id and oa.application_id = ra.application_id and oa.status = true
                where ur.user_id = a.user_id and ur.organization_id = uc.active_organization_id and ur.status = true)
  order by a.user_id limit 1;

  v_root := admin.fn_tenant_root_organization_id(v_org);

  select ra.application_id into v_app
  from admin.user_role ur
  join admin.organization_role orole
    on orole.organization_id = v_org and orole.role_id = ur.role_id and orole.status = true
  join admin.role_application ra on ra.role_id = ur.role_id and ra.status = true
  join admin.organization_application oa
    on oa.organization_id = v_org and oa.application_id = ra.application_id and oa.status = true
  join admin.application app on app.application_id = ra.application_id and app.status = true
  where ur.user_id = v_user_id and ur.organization_id = v_org and ur.status = true
  order by ra.application_id limit 1;

  -- A Platform Administrator, and an organization they are confirmed IN.
  select a.auth_user_id, a.user_id, uc.active_organization_id
    into v_adm_uid, v_adm_id, v_aorg
  from admin.app_user a
  left join admin.user_context uc on uc.user_id = a.user_id
  where a.status = true and admin.fn_user_holds_admin_role(a.user_id)
  order by a.user_id limit 1;

  select app.application_id into v_root_app
  from admin.application app where app.application_code = 'ROOT' and app.status = true limit 1;

  insert into _mh1_probe values (1, 'Discovery: an ordinary non-administrator with an active organization and a role-carried application',
    'found',
    case when v_user_uid is null then 'NOT FOUND — the ordinary-path checks would be vacuous'
         when v_app is null      then 'NO ROLE-CARRIED APPLICATION — the ordinary-path checks would be vacuous'
         else 'found' end);

  insert into _mh1_probe values (2, 'Discovery: a Platform Administrator, and the ROOT application',
    'found',
    concat_ws(', ',
      case when v_adm_uid  is null then 'NO ADMINISTRATOR — the ceiling checks are skipped' end,
      case when v_root_app is null then 'NO ACTIVE ROOT APPLICATION — the ceiling checks are skipped' end,
      case when v_adm_uid is not null and v_root_app is not null then 'found' end));

  insert into _mh1_probe values (3, 'Discovery: the ordinary user''s organization is a DESCENDANT, so the tenant ceiling governs it',
    'descendant',
    case when v_org = admin.fn_provider_organization_id() then 'PROVIDER — no ceiling applies; rerun as a descendant member'
         when v_root is null  then 'NON-CANONICAL'
         when v_root = v_org  then 'TENANT ROOT — check 11 would measure a root, not a ceiling'
         else 'descendant' end);

  -- ── 4-8. STATIC POSTURE ──────────────────────────────────────────────────
  insert into _mh1_probe values (4, 'fn_switch_application is the reviewed post-M-H1 body',
    'e0ede75e048b',
    coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT'));

  insert into _mh1_probe values (5, 'Still SECURITY DEFINER owned by postgres, pinned search_path, executable by authenticated',
    'definer/postgres/pinned, authenticated yes',
    coalesce((select case when p.prosecdef and pg_get_userbyid(p.proowner) = 'postgres'
                            and coalesce(array_to_string(p.proconfig, ','), '') = 'search_path=admin, pg_temp'
                       then 'definer/postgres/pinned' else 'POSTURE CHANGED' end
              from pg_proc p where p.oid = to_regprocedure(v_sig)), 'ABSENT')
      || ', authenticated ' || case when has_function_privilege('authenticated', v_sig, 'EXECUTE') then 'yes' else 'NO' end);

  insert into _mh1_probe values (6, 'The effective-entitlement helper is STILL closed to every client role',
    'closed',
    case when has_function_privilege('public', v_eff, 'EXECUTE')
           or has_function_privilege('anon', v_eff, 'EXECUTE')
           or has_function_privilege('authenticated', v_eff, 'EXECUTE')
           or has_function_privilege('service_role', v_eff, 'EXECUTE')
         then 'OPEN to a client role' else 'closed' end);

  select regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure(v_sig)), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
    into v_body;

  insert into _mh1_probe values (7, 'The gate delegates entirely: helper called, no direct organization_application read, no duplicated hierarchy logic',
    'delegated',
    case when v_body !~ '\mfn_effective_organization_application\M'            then 'DOES NOT CALL THE HELPER'
         when v_body ~* 'from\s+admin\.organization_application'                then 'STILL READS organization_application DIRECTLY'
         when v_body ~ '\m(fn_provider_organization_id|fn_tenant_root_organization_id|parent_organization_id)\M'
                                                                                then 'HIERARCHY LOGIC DUPLICATED HERE'
         else 'delegated' end);

  -- ⚠️ THE CEILING, PART BY PART. If any of these is gone, an administrator reaches
  --    MFIN or WFO — a privilege escalation this migration promised not to make.
  insert into _mh1_probe values (8, 'The Platform Administrator ROOT-only ceiling is intact, and still an if/else over the ordinary path',
    'intact',
    case when position('admin.fn_is_confirmed_administrator_in_org(v_active_org_id)' in v_body) = 0 then 'LOST in_org CONFIRMATION'
         when position('a.application_code = ''ROOT''' in v_body) = 0                              then 'LOST THE ROOT RESTRICTION'
         when position('a.status = true' in v_body) = 0                                            then 'LOST THE APPLICATION-STATUS CHECK'
         when position('Platform administrators use the Administration application from Druthion Platform Operations.' in v_body) = 0
                                                                                                   then 'LOST THE CEILING MESSAGE'
         when v_body !~ 'if\s+admin\.fn_is_confirmed_administrator\(\)\s+then' or v_body !~ '\melse\M'
                                                                                                   then 'NO LONGER AN IF/ELSE CEILING'
         else 'intact' end);

  -- ══════════════════════════════════════════════════════════════════════════
  -- ORDINARY-USER PATH
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp._mh1_be(v_user_uid);

  insert into _mh1_probe values (9, 'ORDINARY: the caller is not a confirmed administrator (or checks 10-17 measure the wrong branch)',
    'yes', case when admin.fn_is_confirmed_administrator() then 'NO — this identity IS an administrator' else 'yes' end);

  insert into _mh1_probe values (10, 'ORDINARY: entitled and role-authorized — the switch is ACCEPTED',
    'ACCEPT', pg_temp._mh1_try(format('select admin.fn_switch_application(%s)', v_app)));

  insert into _mh1_probe values (11, 'ORDINARY: and it set the active application',
    v_app::text,
    coalesce((select uc.active_application_id::text from admin.user_context uc where uc.user_id = v_user_id), 'NOT SET'));

  -- ⚠️ THE CENTRAL CHECK. Revoke the TENANT ROOT. M-H leaves the descendant's raw row
  --    active on purpose — check 13 proves it is still there — and the switch must be
  --    refused anyway. On the live pre-image this was ALLOWED.
  update admin.organization_application set status = false
  where organization_id = v_root and application_id = v_app;

  insert into _mh1_probe values (12, 'ORDINARY: a REVOKED TENANT ROOT blocks the descendant immediately',
    'rejects: is not available to the active organization',
    case when v_root = v_org then 'n/a — the organization under test is its own tenant root'
         else pg_temp._mh1_try(format('select admin.fn_switch_application(%s)', v_app)) end);

  insert into _mh1_probe values (13, 'ORDINARY: RAW SURVIVES — the descendant''s own row is still present and active, yet not effective',
    'raw active=true, effective=false',
    'raw active=' || coalesce((select oa.status::text from admin.organization_application oa
                               where oa.organization_id = v_org and oa.application_id = v_app), 'ROW GONE')
      || ', effective=' || coalesce(admin.fn_effective_organization_application(v_org, v_app)::text, 'NULL'));

  update admin.organization_application set status = true
  where organization_id = v_root and application_id = v_app;

  insert into _mh1_probe values (14, 'ORDINARY: restoring the tenant root restores the switch immediately',
    'ACCEPT', pg_temp._mh1_try(format('select admin.fn_switch_application(%s)', v_app)));

  update admin.application set status = false where application_id = v_app;
  insert into _mh1_probe values (15, 'ORDINARY: a globally INACTIVE application is refused',
    'rejects: is not available to the active organization',
    pg_temp._mh1_try(format('select admin.fn_switch_application(%s)', v_app)));
  update admin.application set status = true where application_id = v_app;

  -- ⚠️ ENTITLEMENT IS NOT AUTHORIZATION. The organization holds this application; the
  --    caller simply has no role carrying it. If this ever ACCEPTS, every member of an
  --    entitled organization can open everything it holds.
  insert into _mh1_probe values (16, 'ORDINARY: entitled but NOT role-authorized — refused by the unchanged authorization half',
    'rejects: You are not authorized to use this application',
    coalesce((select pg_temp._mh1_try(format('select admin.fn_switch_application(%s)', oa.application_id))
              from admin.organization_application oa
              join admin.application a on a.application_id = oa.application_id and a.status = true
              where oa.organization_id = v_org and oa.status = true
                and not exists (select 1 from admin.user_role ur
                                join admin.organization_role orole
                                  on orole.organization_id = v_org and orole.role_id = ur.role_id and orole.status = true
                                join admin.role_application ra
                                  on ra.role_id = ur.role_id and ra.application_id = oa.application_id and ra.status = true
                                where ur.user_id = v_user_id and ur.organization_id = v_org and ur.status = true)
              order by oa.application_id limit 1),
             'n/a — the caller is authorized for every application this organization holds'));

  insert into _mh1_probe values (17, 'ORDINARY: an application not provisioned at all is refused, and NULL is refused',
    'both rejected',
    case when pg_temp._mh1_try('select admin.fn_switch_application(null)') not like 'REJECT%' then 'NULL WAS ACCEPTED'
         when coalesce((select pg_temp._mh1_try(format('select admin.fn_switch_application(%s)', a.application_id))
                        from admin.application a
                        where a.status = true
                          and not exists (select 1 from admin.organization_application oa
                                          where oa.organization_id = v_org and oa.application_id = a.application_id)
                        order by a.application_id limit 1), 'REJECT: n/a') not like 'REJECT%'
              then 'UNPROVISIONED WAS ACCEPTED'
         else 'both rejected' end);

  -- ══════════════════════════════════════════════════════════════════════════
  -- PLATFORM ADMINISTRATOR PATH
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp._mh1_be(v_adm_uid);

  insert into _mh1_probe values (18, 'ADMIN: the caller IS a confirmed Platform Administrator (or checks 19-24 measure the wrong branch)',
    'yes',
    case when v_adm_uid is null then 'n/a — no administrator found'
         when admin.fn_is_confirmed_administrator() then 'yes' else 'NO' end);

  -- Put the administrator somewhere they are confirmed, so the ceiling's own
  -- conditions are satisfiable and the check measures the ceiling, not the context.
  if v_adm_uid is not null then
    select o.organization_id into v_aorg from admin.organization o
    where admin.fn_is_confirmed_administrator_in_org(o.organization_id)
      and exists (select 1 from admin.organization_application oa
                  where oa.organization_id = o.organization_id and oa.application_id = v_root_app and oa.status = true)
    order by o.organization_id limit 1;
    if v_aorg is not null then
      insert into admin.user_context (user_id, active_organization_id) values (v_adm_id, v_aorg)
      on conflict (user_id) do update set active_organization_id = excluded.active_organization_id;
    end if;
  end if;

  insert into _mh1_probe values (19, 'ADMIN: placed in an organization where they are confirmed and ROOT is provisioned',
    'found', case when v_aorg is null then 'NOT FOUND — checks 20-24 are skipped' else 'found' end);

  insert into _mh1_probe values (20, 'ADMIN: ROOT succeeds, under the existing live ceiling conditions',
    'ACCEPT',
    case when v_aorg is null then 'n/a'
         else pg_temp._mh1_try(format('select admin.fn_switch_application(%s)', v_root_app)) end);

  -- Check 21 is the one that proves the ceiling broadens NOTHING, so it has to be
  -- exercised, not skipped. An administrator usually sits in an organization that holds
  -- ROOT and nothing else, which would leave the check with nothing to attempt. So the
  -- probe provisions a non-ROOT application there itself — tenant root first, so M-H's
  -- structural guard is satisfied rather than bypassed — and removes it again before
  -- check 30 measures.
  if v_aorg is not null then
    if not exists (select 1 from admin.organization_application oa
                   join admin.application a on a.application_id = oa.application_id and a.status = true
                   where oa.organization_id = v_aorg and oa.status = true and a.application_code <> 'ROOT'
                     and admin.fn_effective_organization_application(v_aorg, oa.application_id)) then
      select a.application_id into v_other from admin.application a
      where a.status = true and a.application_code <> 'ROOT' order by a.application_id limit 1;
      v_aroot := admin.fn_tenant_root_organization_id(v_aorg);

      if v_other is not null and v_aroot is not null and v_aroot <> v_aorg then
        if exists (select 1 from admin.organization_application
                   where organization_id = v_aroot and application_id = v_other) then
          update admin.organization_application set status = true
          where organization_id = v_aroot and application_id = v_other;
        else
          insert into admin.organization_application (organization_id, application_id, status)
          values (v_aroot, v_other, true);
          insert into _mh1_seeded values (v_aroot, v_other);
        end if;
      end if;

      if v_other is not null then
        if exists (select 1 from admin.organization_application
                   where organization_id = v_aorg and application_id = v_other) then
          update admin.organization_application set status = true
          where organization_id = v_aorg and application_id = v_other;
        else
          insert into admin.organization_application (organization_id, application_id, status)
          values (v_aorg, v_other, true);
          insert into _mh1_seeded values (v_aorg, v_other);
        end if;
      end if;
    end if;
  end if;

  insert into _mh1_probe values (20.5, 'ADMIN: a non-ROOT application is provisioned AND effective here, so check 21 is not vacuous',
    'available',
    coalesce((select 'available'
              from admin.organization_application oa
              join admin.application a on a.application_id = oa.application_id and a.status = true
              where oa.organization_id = v_aorg and oa.status = true and a.application_code <> 'ROOT'
                and admin.fn_effective_organization_application(v_aorg, oa.application_id)
              order by oa.application_id limit 1),
             case when v_aorg is null then 'n/a' else 'NONE — CHECK 21 IS VACUOUS' end));

  -- ⚠️ NO ACCESS BROADENED. The ADMIN role holds role_application rows for MFIN and
  --    WFO, so a ceiling that became an extra arm would admit them. It must not.
  insert into _mh1_probe values (21, 'ADMIN: a NON-ROOT application stays refused even where it IS provisioned and effective',
    'rejects: Platform administrators use the Administration application',
    coalesce((select pg_temp._mh1_try(format('select admin.fn_switch_application(%s)', oa.application_id))
              from admin.organization_application oa
              join admin.application a on a.application_id = oa.application_id and a.status = true
              where oa.organization_id = v_aorg and oa.status = true and a.application_code <> 'ROOT'
                and admin.fn_effective_organization_application(v_aorg, oa.application_id)
              order by oa.application_id limit 1),
             'n/a — no non-ROOT application is provisioned and effective here'));

  -- ⚠️ THE GATE RUNS AHEAD OF THE BRANCH, FOR ADMINISTRATORS TOO. With ROOT
  --    de-provisioned from this organization the entitlement gate must answer first —
  --    an administrator does not get to skip it.
  update admin.organization_application set status = false
  where organization_id = v_aorg and application_id = v_root_app;

  insert into _mh1_probe values (22, 'ADMIN: effective entitlement is checked BEFORE administrator authorization',
    'rejects: is not available to the active organization',
    case when v_aorg is null then 'n/a'
         else pg_temp._mh1_try(format('select admin.fn_switch_application(%s)', v_root_app)) end);

  update admin.organization_application set status = true
  where organization_id = v_aorg and application_id = v_root_app;

  update admin.application set status = false where application_id = v_root_app;
  insert into _mh1_probe values (23, 'ADMIN: a globally inactive ROOT is refused (the ceiling''s own status check, unchanged)',
    'REJECT',
    case when v_aorg is null then 'n/a'
         else left(pg_temp._mh1_try(format('select admin.fn_switch_application(%s)', v_root_app)), 6) end);
  update admin.application set status = true where application_id = v_root_app;

  insert into _mh1_probe values (24, 'ADMIN: ROOT works again once both are restored',
    'ACCEPT',
    case when v_aorg is null then 'n/a'
         else pg_temp._mh1_try(format('select admin.fn_switch_application(%s)', v_root_app)) end);

  -- ── 25-29. NOTHING ELSE MOVED ────────────────────────────────────────────
  insert into _mh1_probe values (25, 'M-H''s objects are intact: helper at its reviewed hash, trigger enabled, unique index present',
    'intact',
    case when coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_eff)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT') <> '24f5040133fb'
           then 'HELPER MOVED'
         when not exists (select 1 from pg_trigger
                          where tgrelid = 'admin.organization_application'::regclass
                            and tgname = 'trg_protect_organization_application_scope'
                            and not tgisinternal and tgenabled = 'O') then 'TRIGGER ABSENT OR DISABLED'
         when to_regclass('admin.uq_organization_application_organization_application') is null then 'UNIQUE INDEX ABSENT'
         else 'intact' end);

  insert into _mh1_probe values (26, 'The hierarchy resolvers M-H1 depends on are unchanged',
    '0 moved',
    coalesce((select string_agg(e.sig || ' is ' || coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT'), '; ' order by e.sig)
              from (values ('admin.fn_tenant_root_organization_id(bigint)', 'c18594894495'),
                           ('admin.fn_protect_organization_hierarchy()',    '7bf95f66229e')) e(sig, h)
              where to_regprocedure(e.sig) is null
                 or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) is distinct from e.h), '0 moved'));

  insert into _mh1_probe values (27, 'No function in admin is PUBLIC-executable, and the D1 onboarding function is a reviewed body',
    '0 public, a reviewed body',
    (select count(*)::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'admin' and p.prokind = 'f' and has_function_privilege('public', p.oid, 'EXECUTE'))
    || ' public, ' ||
    case when coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])')), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT')
              in ('18af20d6fd92','223234b33db3','ddd7e8f5f322') then 'a reviewed body' else 'UNREVIEWED D1 BODY' end);

  insert into _mh1_probe values (28, 'The four organization_application RLS policies are still in place',
    '4', (select count(*)::text from pg_policy where polrelid = 'admin.organization_application'::regclass));

  insert into _mh1_probe values (29, 'Counterfactual: an ordinary read DOES work in this session',
    'true', (select (count(*) > 0)::text from admin.organization_application));

  -- ══ THE PROBE UNDOES ITS OWN WRITES ══════════════════════════════════════
  delete from admin.organization_application oa
  using _mh1_seeded s
  where s.organization_id = oa.organization_id and s.application_id = oa.application_id;

  update admin.organization_application oa set status = b.status
  from _mh1_oa_before b
  where b.organization_id = oa.organization_id and b.application_id = oa.application_id
    and oa.status is distinct from b.status;
  update admin.application a set status = b.status
  from _mh1_app_before b where b.application_id = a.application_id and a.status is distinct from b.status;
  update admin.user_context uc
  set active_organization_id = b.active_organization_id, active_application_id = b.active_application_id
  from _mh1_ctx_before b
  where b.user_id = uc.user_id
    and (uc.active_organization_id is distinct from b.active_organization_id
      or uc.active_application_id  is distinct from b.active_application_id);
  delete from admin.user_context uc
  where not exists (select 1 from _mh1_ctx_before b where b.user_id = uc.user_id);

  select (select count(*) from (
            (select organization_id, application_id, status from admin.organization_application
             except all select organization_id, application_id, status from _mh1_oa_before)
            union all
            (select organization_id, application_id, status from _mh1_oa_before
             except all select organization_id, application_id, status from admin.organization_application)) a)
       + (select count(*) from (
            (select user_id, active_organization_id, active_application_id from admin.user_context
             except all select user_id, active_organization_id, active_application_id from _mh1_ctx_before)
            union all
            (select user_id, active_organization_id, active_application_id from _mh1_ctx_before
             except all select user_id, active_organization_id, active_application_id from admin.user_context)) b)
       + (select count(*) from (
            (select application_id, status from admin.application
             except all select application_id, status from _mh1_app_before)
            union all
            (select application_id, status from _mh1_app_before
             except all select application_id, status from admin.application)) c)
    into v_n;
  insert into _mh1_probe values (30, 'The probe undid every provisioning, application and context change it made',
    '0 differences', v_n::text || ' differences');
end $$;

select p.seq,
       case when p.actual = p.expected then 'PASS'
            when p.actual like 'n/a%' then 'INFO'
            when p.expected like 'rejects: %'
             and p.actual like 'REJECT%'
             and position(substring(p.expected from 10) in p.actual) > 0 then 'PASS'
            else 'FAIL' end as verdict,
       p.name as check, p.expected, p.actual
from _mh1_probe p order by p.seq;

rollback;
