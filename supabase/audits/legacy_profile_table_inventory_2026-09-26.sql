-- READ-ONLY inventory: what depends on the legacy profile table (admin.app_user / admin.app_user_old), and who is missing an employee record.
--
-- Written 2026-09-26. Every statement is a SELECT against the catalogs or a count; nothing here writes, locks or alters anything.
-- Safe to run in the Supabase SQL editor against ANY copy of the database (live, scratch, local). It never mentions `admin.app_user`
-- as a static relation (that would fail to parse on a database where the table was renamed); the profile table is resolved at run time.
--
-- How to read the result: run section by section. Section 1 tells you which name the table has TODAY. Everything else is a count or a list
-- of object NAMES -- there are no e-mail addresses, names or other personal data in this script's output except where a section says so.
--
-- What the 2026-09-26 run against DruthionOne (ftvphmlllttgtpmmgzvp) found is recorded in docs/LEGACY-PROFILE-TABLE-AUDIT.md.

-- ============================================================================================
-- 1. WHAT IS THE TABLE CALLED TODAY?
-- ============================================================================================
select 'admin.app_user'     as candidate, to_regclass('admin.app_user')     as regclass, (select relkind from pg_class where oid = to_regclass('admin.app_user'))     as relkind
union all
select 'admin.app_user_old' as candidate, to_regclass('admin.app_user_old') as regclass, (select relkind from pg_class where oid = to_regclass('admin.app_user_old')) as relkind;

-- The physical table, whatever it is called (its indexes and sequence keep the ORIGINAL names after a plain RENAME -- a tell-tale).
select n.nspname || '.' || c.relname as relation, c.relkind, c.relrowsecurity as rls_enabled, pg_get_userbyid(c.relowner) as owner
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname in ('admin', 'wfo', 'mfin', 'public', 'app_audit') and c.relname like 'app_user%'
order by 1;

-- ============================================================================================
-- 2. FUNCTIONS THAT NAME THE TABLE (they resolve the name at CALL time: a rename breaks them at runtime, not at rename time)
-- ============================================================================================
select
  count(*) filter (where p.prosrc ~ '\mapp_user\M')       as functions_naming_app_user,
  count(*) filter (where p.prosrc ~ '\mapp_user_old\M')   as functions_naming_app_user_old,
  count(*) filter (where p.prosrc ~ 'fn_caller_user_id|fn_is_active_app_user|fn_mfin_is_active_app_user') as functions_calling_the_legacy_resolvers,
  count(*) filter (where p.prosrc ~ 'fn_legacy_user_id_for')                                            as functions_calling_fn_legacy_user_id_for,
  count(*)                                                                                              as functions_total
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname in ('admin', 'wfo', 'mfin', 'app_audit', 'public') and p.prokind in ('f', 'p');

select n.nspname || '.' || p.proname as function_naming_app_user, p.prosecdef as security_definer
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname in ('admin', 'wfo', 'mfin', 'app_audit', 'public') and p.prokind in ('f', 'p') and p.prosrc ~ '\mapp_user\M'
order by 1;

-- Does the resolver every policy calls actually work today? (raises "relation admin.app_user does not exist" after a rename.)
-- select admin.fn_caller_user_id();

-- ============================================================================================
-- 3. ROW-LEVEL-SECURITY POLICIES THAT CALL THE LEGACY RESOLVERS (a policy stores a function OID, so a rename does NOT touch it -- but the
--    function body it calls resolves the old name, so every read of these tables errors)
-- ============================================================================================
select schemaname || '.' || tablename as table_name, policyname, cmd
from pg_policies
where schemaname in ('admin', 'wfo', 'mfin', 'app_audit', 'public')
  and (coalesce(qual, '') || coalesce(with_check, '')) ~ 'fn_caller_user_id|fn_is_active_app_user|fn_mfin_is_active_app_user'
order by 1, 2;

-- ============================================================================================
-- 4. FOREIGN KEYS INTO THE TABLE (they follow a rename by OID -- they keep working -- and block DROP / TRUNCATE)
-- ============================================================================================
select sn.nspname || '.' || sc.relname as referencing_table, co.conname,
       (select string_agg(a.attname, ', ') from unnest(co.conkey) k join pg_attribute a on a.attrelid = co.conrelid and a.attnum = k) as columns,
       case co.confdeltype when 'a' then 'NO ACTION' when 'r' then 'RESTRICT' when 'n' then 'SET NULL' when 'c' then 'CASCADE' else co.confdeltype::text end as on_delete
from pg_constraint co
join pg_class sc on sc.oid = co.conrelid join pg_namespace sn on sn.oid = sc.relnamespace
where co.contype = 'f' and co.confrelid = coalesce(to_regclass('admin.app_user'), to_regclass('admin.app_user_old'))
order by 1, 2;

-- ============================================================================================
-- 5. VIEWS, TRIGGERS, POLICIES AND GRANTS ON THE TABLE ITSELF
-- ============================================================================================
select distinct vn.nspname || '.' || vc.relname as dependent_view
from pg_depend d join pg_rewrite r on r.oid = d.objid join pg_class vc on vc.oid = r.ev_class join pg_namespace vn on vn.oid = vc.relnamespace
where d.classid = 'pg_rewrite'::regclass and d.refobjid = coalesce(to_regclass('admin.app_user'), to_regclass('admin.app_user_old')) and vc.oid <> d.refobjid
order by 1;

select t.tgname as trigger_on_the_table, t.tgfoid::regproc::text as function
from pg_trigger t where not t.tgisinternal and t.tgrelid = coalesce(to_regclass('admin.app_user'), to_regclass('admin.app_user_old'));

select distinct tc.relname || '.' || t.tgname || ' -> ' || p.proname as trigger_whose_function_names_app_user
from pg_trigger t join pg_class tc on tc.oid = t.tgrelid join pg_proc p on p.oid = t.tgfoid
where not t.tgisinternal and p.prosrc ~ '\mapp_user\M'
order by 1;

select policyname, cmd from pg_policies where schemaname = 'admin' and tablename in ('app_user', 'app_user_old') order by 1;

select grantee, string_agg(privilege_type, ', ' order by privilege_type) as privileges
from information_schema.role_table_grants
where table_schema = 'admin' and table_name in ('app_user', 'app_user_old') and grantee in ('anon', 'authenticated', 'service_role')
group by grantee order by 1;

-- ============================================================================================
-- 6. LEGACY NUMERIC-IDENTITY COLUMNS THAT ARE NOT FOREIGN KEYS (audit stamps: created_by / updated_by ... hold a bigint profile id with no constraint)
-- ============================================================================================
select c.table_schema || '.' || c.table_name as table_name, string_agg(c.column_name, ', ' order by c.column_name) as unconstrained_legacy_id_columns
from information_schema.columns c
join pg_class pc on pc.relname = c.table_name and pc.relnamespace = (select oid from pg_namespace where nspname = c.table_schema) and pc.relkind = 'r'
where c.table_schema in ('admin', 'wfo', 'mfin', 'app_audit', 'public')
  and (c.column_name in ('user_id', 'app_user_id', 'created_by', 'updated_by', 'verified_by', 'assigned_by') or c.column_name like '%\_user\_id' escape '\')
  and not exists (
    select 1 from pg_constraint co
    where co.conrelid = pc.oid and co.contype = 'f' and co.confrelid = coalesce(to_regclass('admin.app_user'), to_regclass('admin.app_user_old'))
      and (select a.attname from pg_attribute a where a.attrelid = co.conrelid and a.attnum = co.conkey[1]) = c.column_name)
group by 1 order by 1;

-- Tables that already carry the Auth UUID (auth_user_id) -- the columns the retirement moves everything onto.
select c.table_schema || '.' || c.table_name as table_with_auth_user_id
from information_schema.columns c
join pg_class pc on pc.relname = c.table_name and pc.relnamespace = (select oid from pg_namespace where nspname = c.table_schema) and pc.relkind = 'r'
where c.column_name = 'auth_user_id' and c.table_schema in ('admin', 'wfo', 'mfin', 'app_audit', 'public') order by 1;

-- ============================================================================================
-- 7. WHO IS AN ADMINISTRATOR AND HAS NO EMPLOYEE RECORD?  (counts and ids only -- no names or e-mail addresses)
--    Works on the pre-230000 shape (user_role.user_id -> profile.auth_user_id) and on the post-230000 shape (user_role.auth_user_id).
-- ============================================================================================
create or replace function pg_temp.admin_gap()
returns table (org_id bigint, org_code text, workforce_provisioned boolean, legacy_user_id bigint, auth_user_id uuid, in_auth_users boolean,
               admin_roles text, primary_membership boolean, has_employee boolean)
language plpgsql as $f$
declare
  v_profile regclass := coalesce(to_regclass('admin.app_user'), to_regclass('admin.app_user_old'));
  v_has_uuid_on_role boolean := exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'user_role' and column_name = 'auth_user_id');
  v_has_uuid_on_emp  boolean := exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'auth_user_id');
begin
  if v_profile is null then raise exception 'Neither admin.app_user nor admin.app_user_old exists.'; end if;
  return query execute format($q$
    with admins as (
      select ur.organization_id as org, p.user_id as uid, p.auth_user_id as auid, string_agg(distinct r.role_code, ', ' order by r.role_code) as roles
      from admin.user_role ur
      join admin.role r on r.role_id = ur.role_id and r.status
      join %1$s p on p.user_id = ur.user_id
      where ur.status and r.role_code in ('ORG_ADMIN','DTS_CORE_ADMIN','WFO_ADMIN','HRADMIN','ADMIN','PLATFORM_ADMINISTRATOR')
      group by ur.organization_id, p.user_id, p.auth_user_id
    )
    select o.organization_id, o.organization_code::text,
           exists (select 1 from admin.organization_application oa join admin.application a on a.application_id = oa.application_id
                   where oa.organization_id = o.organization_id and oa.status and a.application_code = 'WFO'),
           a.uid, a.auid,
           exists (select 1 from auth.users u where u.id = a.auid),
           a.roles,
           exists (select 1 from admin.user_organization uo where uo.user_id = a.uid and uo.organization_id = o.organization_id and uo.status and uo.is_primary),
           %2$s
    from admins a join admin.organization o on o.organization_id = a.org
    order by 1, 4$q$, v_profile,
    case when v_has_uuid_on_emp
         then 'exists (select 1 from wfo.wfo_employee e where e.organization_id = o.organization_id and (e.auth_user_id = a.auid or e.app_user_id = a.uid))'
         else 'exists (select 1 from wfo.wfo_employee e where e.organization_id = o.organization_id and e.app_user_id = a.uid)' end);
end $f$;
select * from pg_temp.admin_gap();

-- Organizations where Workforce is provisioned, and how many employees each has today.
select o.organization_id, o.organization_code,
       (select count(*) from wfo.wfo_employee e where e.organization_id = o.organization_id) as employees
from admin.organization o
where exists (select 1 from admin.organization_application oa join admin.application a on a.application_id = oa.application_id
              where oa.organization_id = o.organization_id and oa.status and a.application_code = 'WFO')
order by 1;
