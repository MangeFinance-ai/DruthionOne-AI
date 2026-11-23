-- Read-only verify for mfin_c14_01_import_center_staged_PROPOSED.sql. Selects only.
-- Queries 0-3 run before or after applying; 4-7 read what C14 creates, so they only work afterwards.

-- 0. Readiness: the live core contains each line C14 substitutes exactly once (expect 1 in every row),
--    and the IMPORT privilege exists.
select k.line as core_line, (length(p.prosrc) - length(replace(p.prosrc, k.line, ''))) / length(k.line) as occurrences
from pg_proc p,
     (values ('v_org := mfin.fn_mfin_write_org(''MFIN_ADM_IMPORT'', ''CREATE'');'),
             ('if not mfin.fn_mfin_has_privilege(v_org, array[v_screen], ''CREATE'') then'),
             ('raise exception ''You can import % records only if you can create them by hand in this organization.'', v_entity'),
             ('perform pg_advisory_xact_lock(hashtextextended(''mfin.import:'' || v_org, 0));')) as k(line)
where p.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure
union all
-- The open-ar duplicate line, unfixed (as C14 found it) or fixed by C14c (C14's substitution 4 text): expect 1.
select 'open-ar duplicate line (unfixed, or fixed by C14c)',
       (length(p.prosrc) - length(replace(p.prosrc, k.old_line, ''))) / length(k.old_line)
       + (length(p.prosrc) - length(replace(p.prosrc, k.new_line, ''))) / length(k.new_line)
from pg_proc p,
     (values ('and l.description = ''Opening balance — '' || v_key))',
              'and (upper(l.description) = upper(''Opening balance — '' || v_key) or upper(left(l.description, length(''Opening balance — '' || v_key) + 8)) = upper(''Opening balance — '' || v_key || '' (dated ''))))')) as k(old_line, new_line)
where p.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure
union all
select 'privilege IMPORT exists', count(*)::int from admin.privilege where privilege_code::text = 'IMPORT';

-- 1. WHO CAN IMPORT EACH TYPE, per organization (180, 221). Staged import (C14) needs a role ASSIGNED on each
--    interface whose grant there includes: IMPORT on MFIN_ADM_IMPORT, IMPORT on the record type's screen, and
--    for open-ar / open-ap also CREATE (or FULL_ACCESS) on that invoice screen. FULL_ACCESS never includes
--    IMPORT. At run time the session must also be an active app user with this organization active and no
--    password change pending. One row per organization, user and type; can_import = all three.
with priv as (
  select ur.organization_id as org, ur.auth_user_id as uid, ai.interface_code as code, r.role_code::text as role, p.privilege_code::text as privilege
  from admin.user_role ur
  join admin.role r on r.role_id = ur.role_id
  join admin.application_interface ai on ai.interface_id = ur.interface_id
  join admin.role_interface_privilege rip on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id and rip.status and rip.effect = 'ALLOW'
  join admin.privilege p on p.privilege_id = rip.privilege_id
  where ur.status and ur.organization_id in (180, 221)
    and ai.interface_code in ('MFIN_ADM_IMPORT', 'MFIN_MI_CUSTOMER', 'MFIN_MO_VENDOR', 'MFIN_ADM_PROJECT', 'MFIN_ADM_COA', 'MFIN_MI_INVOICE', 'MFIN_MO_INVOICE')
),
types(import_type, screen) as (values ('customer', 'MFIN_MI_CUSTOMER'), ('vendor', 'MFIN_MO_VENDOR'), ('project', 'MFIN_ADM_PROJECT'),
                                      ('account', 'MFIN_ADM_COA'), ('open-ar', 'MFIN_MI_INVOICE'), ('open-ap', 'MFIN_MO_INVOICE')),
users as (select distinct org, uid from priv),
grid as (
  select u.org, u.uid, t.import_type, t.screen,
         exists (select 1 from priv x where x.org = u.org and x.uid = u.uid and x.code = 'MFIN_ADM_IMPORT' and x.privilege = 'IMPORT') as import_on_import,
         exists (select 1 from priv x where x.org = u.org and x.uid = u.uid and x.code = t.screen and x.privilege = 'IMPORT') as import_on_screen,
         case when t.import_type like 'open-%'
              then exists (select 1 from priv x where x.org = u.org and x.uid = u.uid and x.code = t.screen and x.privilege in ('CREATE', 'FULL_ACCESS')) end as create_on_invoice_screen,
         (select string_agg(distinct x.role, ',' order by x.role) from priv x where x.org = u.org and x.uid = u.uid) as roles
  from users u cross join types t
)
select org as organization_id, import_type, uid as auth_user_id, roles, import_on_import, import_on_screen, create_on_invoice_screen,
       import_on_import and import_on_screen and coalesce(create_on_invoice_screen, true) as can_import
from grid
order by org, import_type, can_import desc, roles, uid;

-- 2. The same, summarised: how many users can import each type in each organization, and with which roles.
with priv as (
  select ur.organization_id as org, ur.auth_user_id as uid, ai.interface_code as code, r.role_code::text as role, p.privilege_code::text as privilege
  from admin.user_role ur
  join admin.role r on r.role_id = ur.role_id
  join admin.application_interface ai on ai.interface_id = ur.interface_id
  join admin.role_interface_privilege rip on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id and rip.status and rip.effect = 'ALLOW'
  join admin.privilege p on p.privilege_id = rip.privilege_id
  where ur.status and ur.organization_id in (180, 221)
),
types(import_type, screen) as (values ('customer', 'MFIN_MI_CUSTOMER'), ('vendor', 'MFIN_MO_VENDOR'), ('project', 'MFIN_ADM_PROJECT'),
                                      ('account', 'MFIN_ADM_COA'), ('open-ar', 'MFIN_MI_INVOICE'), ('open-ap', 'MFIN_MO_INVOICE')),
orgs(org) as (values (180::bigint), (221::bigint))
select o.org as organization_id, t.import_type, count(distinct p.uid) as users_who_can_import,
       string_agg(distinct p.role, ',' order by p.role) as their_roles_on_import
from orgs o cross join types t
left join priv p on p.org = o.org and p.code = 'MFIN_ADM_IMPORT' and p.privilege = 'IMPORT'
  and exists (select 1 from priv s where s.org = p.org and s.uid = p.uid and s.code = t.screen and s.privilege = 'IMPORT')
  and (t.import_type not like 'open-%' or exists (select 1 from priv c where c.org = p.org and c.uid = p.uid and c.code = t.screen and c.privilege in ('CREATE', 'FULL_ACCESS')))
group by o.org, t.import_type order by 1, 2;

-- 3. Role grants of IMPORT on the seven interfaces (C14 adds OWNER / ACCOUNTANT / MFIN_ADMIN / FINAD where missing).
select r.role_code::text as role_code, ai.interface_code, p.privilege_code::text as privilege_code, rip.status,
       exists (select 1 from information_schema.tables where table_schema = 'mfin' and table_name = 'migration_grant_ledger') as ledger_exists
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.privilege p on p.privilege_id = rip.privilege_id
join admin.application_interface ai on ai.interface_id = rip.interface_id
where p.privilege_code::text = 'IMPORT'
  and ai.interface_code in ('MFIN_ADM_IMPORT', 'MFIN_MI_CUSTOMER', 'MFIN_MO_VENDOR', 'MFIN_ADM_PROJECT', 'MFIN_ADM_COA', 'MFIN_MI_INVOICE', 'MFIN_MO_INVOICE')
order by 1, 2;

-- ── After applying ─────────────────────────────────────────────────────────

-- 4. The derived core still matches the live core with C14's substitutions (expect in_sync = true).
--    false means fn_mfin_import_run_core changed after C14: the staged path needs a new file.
select md5(c.prosrc) as live_core_md5, md5(s.prosrc) as stage_core_md5,
       s.prosrc = (with recursive patch as (
                          select 0 as ord, c.prosrc as src
                          union all
                          select k.ord, replace(p.src, k.old_text, k.new_text)
                          from patch p join mfin.fn_mfin_import_center_core_patch() k on k.ord = p.ord + 1)
                        select src from patch order by ord desc limit 1) as in_sync
from pg_proc c, pg_proc s
where c.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure
  and s.oid = 'mfin.fn_mfin_import_stage_core(text,text,jsonb,boolean)'::regprocedure;

-- 5. C14's objects: functions (RPCs for authenticated only), tables (RLS, SELECT only), ledger rows.
select p.oid::regprocedure as signature, p.prosecdef as security_definer, p.proconfig,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and (p.proname like 'fn_mfin_import%' or p.proname = 'fn_mfin_guard_import_stage_no_delete')
order by 1;

select c.relname, c.relrowsecurity as rls,
       (select count(*) from pg_policies p where p.schemaname = 'mfin' and p.tablename = c.relname) as policies,
       has_table_privilege('authenticated', c.oid, 'select') as auth_select, has_table_privilege('authenticated', c.oid, 'insert') as auth_insert,
       has_table_privilege('authenticated', c.oid, 'update') as auth_update, has_table_privilege('anon', c.oid, 'select') as anon_select
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'mfin' and c.relname in ('import_stage_job', 'import_stage_row');

select g.migration_code, r.role_code::text as role_code, ai.interface_code, p.privilege_code::text as privilege_code
from mfin.migration_grant_ledger g
join admin.role r on r.role_id = g.role_id join admin.privilege p on p.privilege_id = g.privilege_id
join admin.application_interface ai on ai.interface_id = g.interface_id
where g.migration_code = 'C14' order by 2, 3;

-- 6. Staged imports per organization and status; staged jobs past their 7 days (they expire on the next
--    commit attempt); and the invariant that row data exists only while a job is STAGED (expect 0).
select organization_id, import_type, status, count(*) as jobs, sum(total_rows) as rows
from mfin.import_stage_job group by 1, 2, 3 order by 1, 2, 3;
select id, organization_id, import_type, staged_at, expires_at from mfin.import_stage_job where status = 'STAGED' and now() > expires_at;
select count(*) as rows_with_data_on_closed_jobs
from mfin.import_stage_row r join mfin.import_stage_job j on j.id = r.job_id where j.status <> 'STAGED' and r.payload is not null;

-- 7. The audit trail of the staged path, newest first.
select organization_id, occurred_at, event_type, entity_id as stage_job_id, actor, detail->>'importType' as import_type,
       detail->>'refusal' as refusal_code, detail
from mfin.audit_event where event_type in ('IMPORT_STAGED', 'IMPORT_COMMITTED', 'IMPORT_DISCARDED', 'IMPORT_REFUSED')
order by occurred_at desc limit 100;
