-- ═══════════════════════════════════════════════════════════════════════════════
-- Foundation verification — read-only.
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- Creates nothing, changes nothing, touches no row of data. Every statement
-- reads a system catalog or counts rows in a registry table.
--
-- Prints one line per check:
--
--     PASS | <area> | <check>            | <detail>
--     FAIL | <area> | <check>            | <detail>
--     INFO | <area> | <check>            | <detail>
--
-- ⚠️ `FAIL` AT THE START OF A LINE IS THE CONTRACT.
--    scripts/foundation/bootstrap-db.mjs greps for `^FAIL` and exits non-zero on
--    any match, which is why the output is unaligned and tuples-only below. A
--    check that cannot decide says INFO, never PASS — "we could not tell" and
--    "it is fine" are different answers and only one of them should let a
--    deployment through.
--
-- ⚠️ IT PRINTS NO CREDENTIAL, NO TOKEN AND NO EMAIL ADDRESS. Counts and object
--    names only. Its output is meant to be pasteable into a ticket.
--
-- USAGE
--   psql "$DATABASE_URL" -f supabase/probes/foundation_verify.sql

\pset format unaligned
\pset tuples_only on
\pset fieldsep ' | '

-- ═════════════════════════════════════════════════════════════════════════════
-- 1. SCHEMAS
-- ═════════════════════════════════════════════════════════════════════════════
select
  case when exists (select 1 from pg_namespace where nspname = 'druthion_test')
       then 'PASS' else 'FAIL' end,
  'schema', 'druthion_test exists',
  'the schema every object lives in today';

with wanted(name) as (values ('admin'), ('mfin'), ('wforce'))
select
  case when exists (select 1 from pg_namespace where nspname = w.name)
       then 'PASS' else 'FAIL' end,
  'schema', w.name || ' exists',
  'created by 20260926100000_foundation_domain_schemas.sql'
from wanted w;

-- ⚠️ EMPTY IS THE EXPECTED STATE, NOT A PROBLEM. FOUNDATION-1 creates the domain
--    schemas and moves nothing into them. An object appearing here before the
--    move migration is written and tested is the thing worth noticing.
select
  'INFO', 'schema', 'objects in the domain schemas',
  coalesce(string_agg(n.nspname || '=' || c.cnt, ', ' order by n.nspname), 'admin=0, mfin=0, wforce=0')
from (values ('admin'), ('mfin'), ('wforce')) n(nspname)
left join lateral (
  select count(*) cnt from pg_class k join pg_namespace s on s.oid = k.relnamespace
  where s.nspname = n.nspname
) c on true;

-- ═════════════════════════════════════════════════════════════════════════════
-- 2. ADMIN — the tables the platform cannot start without
-- ═════════════════════════════════════════════════════════════════════════════
with required(name) as (values
  ('organization'), ('app_user'), ('role'), ('privilege'), ('user_role'),
  ('role_interface_privilege'), ('application'), ('application_module'),
  ('application_interface'), ('country'), ('state'), ('city'))
select
  case when to_regclass('druthion_test.' || r.name) is not null then 'PASS' else 'FAIL' end,
  'admin', 'table ' || r.name,
  case when to_regclass('druthion_test.' || r.name) is not null then 'present' else 'MISSING' end
from required r;

-- ═════════════════════════════════════════════════════════════════════════════
-- 3. ADMIN — seed content
-- ═════════════════════════════════════════════════════════════════════════════
-- ⚠️ EACH OF THESE IS GUARDED BY ITS OWN to_regclass. A missing table already
--    failed above; counting rows in it would raise and abort the whole probe,
--    turning one missing table into no report at all.
select
  case when (select count(*) from druthion_test.role) > 0 then 'PASS' else 'FAIL' end,
  'admin', 'roles seeded',
  (select count(*)::text || ' role(s): ' || coalesce(string_agg(role_code, ', ' order by role_code), '-')
   from druthion_test.role)
where to_regclass('druthion_test.role') is not null;

select
  case when (select count(*) from druthion_test.privilege) > 0 then 'PASS' else 'FAIL' end,
  'admin', 'privileges seeded',
  (select count(*)::text || ' privilege(s): ' || coalesce(string_agg(privilege_code, ', ' order by privilege_code), '-')
   from druthion_test.privilege)
where to_regclass('druthion_test.privilege') is not null;

select
  case when (select count(*) from druthion_test.organization where status) > 0 then 'PASS' else 'FAIL' end,
  'admin', 'at least one active organization',
  (select count(*)::text || ' active' from druthion_test.organization where status)
where to_regclass('druthion_test.organization') is not null;

-- ═════════════════════════════════════════════════════════════════════════════
-- 4. ADMIN — the application registry, and the three codes the frontend matches
-- ═════════════════════════════════════════════════════════════════════════════
-- ⚠️ THESE THREE STRINGS ARE LOAD-BEARING IN THE BROWSER:
--       ROOT  src/features/launcher/product-catalog.ts:32
--       MFIN  src/features/mfin/services/mfin-navigation.service.ts:6
--       WFO   src/features/wfo/wfo-navigation.service.ts:4
--    Each is compared with `===`. A code that does not match produces an EMPTY
--    product, with no error anywhere — which is exactly the WFO/WFO00001 defect
--    this probe exists to catch before a user finds it.
with expected(code, route) as (values ('ROOT', '/admin'), ('MFIN', '/mfin'), ('WFO', '/wfo'))
select
  case when a.application_id is null then 'FAIL'
       when a.route is distinct from e.route then 'FAIL'
       when a.status is not true then 'FAIL'
       else 'PASS' end,
  'admin', 'application ' || e.code,
  case when a.application_id is null
         then 'NO application carries this code — the frontend matches it verbatim and will render an empty product'
       when a.route is distinct from e.route
         then 'route is ' || coalesce(a.route, '<null>') || ', expected ' || e.route
       when a.status is not true
         then 'registered but inactive'
       else 'active at ' || a.route end
from expected e
left join druthion_test.application a on a.application_code = e.code;

select
  case when count(*) = 0 then 'PASS' else 'FAIL' end,
  'admin', 'one active application per route',
  case when count(*) = 0 then 'no duplicates'
       else count(*)::text || ' route(s) claimed by more than one active application: '
            || string_agg(route, ', ') end
from (
  select route from druthion_test.application
  where status = true and route is not null
  group by route having count(*) > 1
) dupes;

select
  case when count(*) = 0 then 'PASS' else 'FAIL' end,
  'admin', 'no orphan interface grants',
  case when count(*) = 0 then 'every role_interface_privilege row resolves'
       else count(*)::text || ' grant(s) point at an interface or privilege that does not exist' end
from druthion_test.role_interface_privilege rip
where to_regclass('druthion_test.role_interface_privilege') is not null
  and (not exists (select 1 from druthion_test.application_interface ai where ai.interface_id = rip.interface_id)
    or not exists (select 1 from druthion_test.privilege p where p.privilege_id = rip.privilege_id)
    or not exists (select 1 from druthion_test.role r where r.role_id = rip.role_id));

select
  case when count(*) = 0 then 'PASS' else 'FAIL' end,
  'admin', 'no orphan user_role rows',
  case when count(*) = 0 then 'every user_role row resolves'
       else count(*)::text || ' row(s) point at a missing user or role' end
from druthion_test.user_role ur
where to_regclass('druthion_test.user_role') is not null
  and (not exists (select 1 from druthion_test.app_user au where au.user_id = ur.user_id)
    or not exists (select 1 from druthion_test.role r where r.role_id = ur.role_id));

-- ═════════════════════════════════════════════════════════════════════════════
-- 5. ADMIN — a system administrator exists and can actually reach something
-- ═════════════════════════════════════════════════════════════════════════════
select
  case when count(*) > 0 then 'PASS' else 'FAIL' end,
  'admin', 'an administrator account exists',
  count(*)::text || ' active app_user(s) hold an ADMIN-family role'
from druthion_test.app_user au
join druthion_test.user_role ur on ur.user_id = au.user_id and ur.status = true
join druthion_test.role r on r.role_id = ur.role_id
where au.status = true
  and r.role_code in ('ADMIN', 'SYSADMIN', 'SYSTEM_ADMINISTRATOR');

-- ⚠️ EXISTING IS NOT THE SAME AS ENTITLED. An administrator with no interface
--    grants signs in successfully and sees an empty shell — the failure mode
--    that reads as "the app is broken" and is really "the bootstrap stopped
--    half way".
select
  case when count(*) > 0 then 'PASS' else 'FAIL' end,
  'admin', 'the administrator role can reach interfaces',
  count(*)::text || ' interface grant(s) on ADMIN-family roles'
from druthion_test.role_interface_privilege rip
join druthion_test.role r on r.role_id = rip.role_id
where r.role_code in ('ADMIN', 'SYSADMIN', 'SYSTEM_ADMINISTRATOR')
  and rip.status = true;

-- ═════════════════════════════════════════════════════════════════════════════
-- 6. MFIN
-- ═════════════════════════════════════════════════════════════════════════════
with required(name) as (values
  ('legal_entity'), ('accounting_book'), ('fiscal_calendar'), ('fiscal_year'),
  ('accounting_period'), ('chart_of_accounts'), ('account'), ('customer'),
  ('vendor'), ('project'), ('payment_term'), ('document_sequence'),
  ('ar_invoice'), ('ar_invoice_line'), ('ap_invoice'), ('ap_invoice_line'),
  ('receipt'), ('receipt_allocation'), ('payment'), ('payment_allocation'))
select
  case when to_regclass('druthion_test.' || r.name) is not null then 'PASS' else 'FAIL' end,
  'mfin', 'table ' || r.name,
  case when to_regclass('druthion_test.' || r.name) is not null then 'present' else 'MISSING' end
from required r;

-- ⚠️ MATCHED BY NAME AND ARGUMENT TYPES VIA to_regprocedure, NOT BY COMPARING
--    pg_get_function_identity_arguments TO A STRING. That string includes
--    ARGUMENT NAMES (`p_session_id text, …`), so a `= 'text, bigint'` test never
--    matches and quietly reports every function as missing.
with required(sig) as (values
  ('druthion_test.fn_caller_organization_id()'),
  ('druthion_test.fn_caller_user_id()'),
  ('druthion_test.fn_is_confirmed_administrator()'),
  ('druthion_test.fn_platform_initialized()'))
select
  case when to_regprocedure(r.sig) is not null then 'PASS' else 'FAIL' end,
  'mfin', 'function ' || split_part(split_part(r.sig, '.', 2), '(', 1),
  case when to_regprocedure(r.sig) is not null then 'present' else 'MISSING' end
from required r;

select
  case when count(*) >= 10 then 'PASS' else 'FAIL' end,
  'mfin', 'fn_mfin_* contract family',
  count(*)::text || ' fn_mfin_* function(s) — the write contracts and tenant-alignment helpers'
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'druthion_test' and p.proname like 'fn\_mfin\_%';

-- ═════════════════════════════════════════════════════════════════════════════
-- 7. WFORCE
-- ═════════════════════════════════════════════════════════════════════════════
with required(name) as (values
  ('wfo_person'), ('wfo_project'), ('wfo_task'), ('wfo_timesheet'),
  ('wfo_leave_request'), ('wfo_requirement'), ('wfo_onboarding_item'),
  ('wfo_knowledge_article'))
select
  case when to_regclass('druthion_test.' || r.name) is not null then 'PASS' else 'FAIL' end,
  'wforce', 'table ' || r.name,
  case when to_regclass('druthion_test.' || r.name) is not null then 'present' else 'MISSING' end
from required r;

select
  case when count(*) > 0 then 'PASS' else 'FAIL' end,
  'wforce', 'navigation registered',
  count(*)::text || ' active WFO interface(s)'
from druthion_test.application_interface ai
join druthion_test.application a on a.application_id = ai.application_id
where a.application_code = 'WFO' and ai.status = true;

-- ═════════════════════════════════════════════════════════════════════════════
-- 8. SECURITY
-- ═════════════════════════════════════════════════════════════════════════════
-- Tables holding tenant data must have RLS enabled. RLS enabled with no policy
-- denies everything, which is safe; RLS disabled is the dangerous state.
with tenant_tables(name) as (values
  ('app_user'), ('organization'), ('user_role'), ('role_interface_privilege'),
  ('customer'), ('vendor'), ('project'), ('legal_entity'), ('account'),
  ('ar_invoice'), ('ap_invoice'), ('receipt'), ('payment'))
select
  case when c.relrowsecurity then 'PASS' else 'FAIL' end,
  'security', 'RLS on ' || t.name,
  case when c.relrowsecurity then 'enabled (' || (
         select count(*)::text from pg_policy pol where pol.polrelid = c.oid) || ' policy/policies)'
       else 'DISABLED — every authenticated user can read every tenant''s rows' end
from tenant_tables t
join pg_class c on c.oid = to_regclass('druthion_test.' || t.name)
where to_regclass('druthion_test.' || t.name) is not null;

-- ⚠️ `anon` IS THE PRE-SIGN-IN ROLE. It needs nothing in this schema. A table
--    privilege here is reachable by anybody holding the public anon key, which
--    is in the browser bundle by design.
select
  case when count(*) = 0 then 'PASS' else 'FAIL' end,
  'security', 'anon holds no table privileges',
  case when count(*) = 0 then 'none'
       else count(*)::text || ' table privilege(s) granted to anon: '
            || string_agg(distinct table_name, ', ') end
from information_schema.role_table_grants
where grantee = 'anon' and table_schema = 'druthion_test';

-- ⚠️ A SECURITY DEFINER FUNCTION WITHOUT A PINNED search_path RUNS WITH THE
--    CALLER'S search_path AND THE OWNER'S PRIVILEGES. That is the standard
--    privilege-escalation shape, and it is why every definer function in this
--    repository carries `set search_path = druthion_test, pg_temp`.
select
  case when count(*) = 0 then 'PASS' else 'FAIL' end,
  'security', 'every definer function pins search_path',
  case when count(*) = 0 then 'all pinned'
       else count(*)::text || ' unpinned: ' || string_agg(p.proname, ', ' order by p.proname) end
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'druthion_test'
  and p.prosecdef
  and not exists (
    select 1 from unnest(coalesce(p.proconfig, array[]::text[])) cfg
    where cfg like 'search\_path=%');

-- ⚠️ INFO, NOT PASS/FAIL. `pgrst.db_schemas` may be set on the database, on the
--    `authenticator` role, or in the platform's own configuration where this
--    query cannot see it. Reporting "not exposed" from a null reading would be
--    a false alarm on a perfectly working project.
select
  'INFO', 'security', 'PostgREST exposed schemas',
  coalesce(
    (select setting from pg_settings where name = 'pgrst.db_schemas'),
    (select array_to_string(rolconfig, ' ') from pg_roles where rolname = 'authenticator'),
    'not readable from here — check Project Settings → API → Exposed schemas. '
    || 'admin/mfin/wforce must be listed BEFORE any object moves into them.');
