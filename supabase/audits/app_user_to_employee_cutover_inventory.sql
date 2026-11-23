-- READ ONLY. Run before 20260930311000 and save/export every result grid.
-- This inventories physical foreign keys, identity coverage, organization contexts, application
-- provisioning and role grants without changing any row.

-- 1. Every physical foreign key that still points to admin.app_user.
select
  c.conname as constraint_name,
  c.conrelid::regclass::text as referencing_table,
  string_agg(a.attname, ', ' order by key_columns.ordinality) as referencing_columns,
  pg_get_constraintdef(c.oid) as definition
from pg_constraint c
cross join lateral unnest(c.conkey) with ordinality as key_columns(attnum, ordinality)
join pg_attribute a on a.attrelid = c.conrelid and a.attnum = key_columns.attnum
where c.contype = 'f' and c.confrelid = 'admin.app_user'::regclass
group by c.oid, c.conname, c.conrelid
order by referencing_table, constraint_name;

-- 2. Objects that name the legacy table in their current database definition.
select 'function' as object_type, n.nspname || '.' || p.proname as object_name
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where case when p.prokind in ('f', 'p') then pg_get_functiondef(p.oid) ilike '%admin.app_user%' else false end
union all
select 'view', schemaname || '.' || viewname
from pg_views
where definition ilike '%app_user%'
union all
select 'policy', schemaname || '.' || tablename || '.' || policyname
from pg_policies
where coalesce(qual, '') ilike '%app_user%' or coalesce(with_check, '') ilike '%app_user%'
order by object_type, object_name;

-- 3. High-level migration coverage. A profile may require more than one employee because each
-- active organization membership is a separate tenant context.
with contexts as (
  select distinct au.user_id, au.auth_user_id, uo.organization_id
  from admin.app_user au
  join admin.user_organization uo
    on uo.status = true
   and ((au.auth_user_id is not null and uo.auth_user_id = au.auth_user_id)
        or (uo.auth_user_id is null and uo.user_id = au.user_id))
  union
  select au.user_id, au.auth_user_id, au.organization_id
  from admin.app_user au
  where au.organization_id is not null
)
select
  (select count(*) from admin.app_user) as app_users,
  (select count(*) from admin.app_user where auth_user_id is not null) as app_users_with_auth,
  (select count(*) from admin.app_user where auth_user_id is null) as app_users_without_auth,
  (select count(*) from contexts) as expected_employee_contexts,
  (select count(*) from contexts c join wfo.wfo_employee e
    on e.organization_id = c.organization_id and e.auth_user_id = c.auth_user_id
    where c.auth_user_id is not null) as auth_contexts_already_employees,
  (select count(*) from contexts c left join wfo.wfo_employee e
    on e.organization_id = c.organization_id and e.auth_user_id = c.auth_user_id
    where c.auth_user_id is not null and e.employee_id is null) as auth_contexts_missing_employees,
  (select count(*) from admin.user_organization) as membership_rows,
  (select count(*) from admin.user_role) as role_grant_rows,
  (select count(*) from admin.organization_application) as organization_application_rows;

-- 4. Per-profile/per-organization reconciliation. Roles and applications shown here are evidence;
-- the migration does not recreate them.
with contexts as (
  select distinct
    au.user_id, au.auth_user_id, uo.organization_id, true as active_membership,
    coalesce(uo.is_primary, false) as is_primary
  from admin.app_user au
  join admin.user_organization uo
    on uo.status = true
   and ((au.auth_user_id is not null and uo.auth_user_id = au.auth_user_id)
        or (uo.auth_user_id is null and uo.user_id = au.user_id))
  union
  select au.user_id, au.auth_user_id, au.organization_id, false, false
  from admin.app_user au
  where au.organization_id is not null
    and not exists (
      select 1 from admin.user_organization uo
      where uo.status = true and uo.organization_id = au.organization_id
        and ((au.auth_user_id is not null and uo.auth_user_id = au.auth_user_id)
             or (uo.auth_user_id is null and uo.user_id = au.user_id))
    )
)
select
  au.user_id as legacy_app_user_id,
  au.auth_user_id,
  au.email,
  au.display_name,
  au.status as profile_active,
  au.account_state,
  c.organization_id,
  o.organization_name,
  c.active_membership,
  c.is_primary,
  e.employee_id,
  e.employee_number,
  e.employment_status,
  coalesce((
    select array_agg(distinct r.role_code order by r.role_code)
    from admin.user_role ur
    join admin.role r on r.role_id = ur.role_id
    where ur.organization_id = c.organization_id and ur.status = true
      and ((c.auth_user_id is not null and ur.auth_user_id = c.auth_user_id)
           or (ur.auth_user_id is null and ur.user_id = c.user_id))
  ), '{}'::text[]) as role_codes,
  coalesce((
    select array_agg(distinct a.application_code order by a.application_code)
    from admin.user_role ur
    join admin.application a on a.application_id = ur.application_id
    where ur.organization_id = c.organization_id and ur.status = true
      and ((c.auth_user_id is not null and ur.auth_user_id = c.auth_user_id)
           or (ur.auth_user_id is null and ur.user_id = c.user_id))
  ), '{}'::text[]) as granted_applications,
  coalesce((
    select array_agg(distinct a.application_code order by a.application_code)
    from admin.organization_application oa
    join admin.application a on a.application_id = oa.application_id
    where oa.organization_id = c.organization_id and oa.status = true
  ), '{}'::text[]) as provisioned_applications
from contexts c
join admin.app_user au on au.user_id = c.user_id
left join admin.organization o on o.organization_id = c.organization_id
left join wfo.wfo_employee e
  on e.organization_id = c.organization_id and e.auth_user_id = c.auth_user_id
order by c.organization_id, au.user_id;

-- 5. Rows that require a decision rather than automatic migration.
select
  au.user_id,
  au.auth_user_id,
  au.email,
  case
    when au.organization_id is null
      and not exists (select 1 from admin.user_organization uo where uo.user_id = au.user_id and uo.status = true)
      then 'organization_missing'
    when au.auth_user_id is not null
      and not exists (select 1 from auth.users u where u.id = au.auth_user_id)
      then 'auth_user_missing'
    when au.auth_user_id is not null
      and (select count(*) from admin.app_user x where x.auth_user_id = au.auth_user_id) > 1
      then 'ambiguous_duplicate_profiles_for_auth_user'
    when coalesce((select u.raw_app_meta_data ->> 'non_employee' from auth.users u where u.id = au.auth_user_id), 'false') = 'true'
      then 'explicit_non_employee_identity'
    when (select u.raw_app_meta_data ->> 'account_kind' from auth.users u where u.id = au.auth_user_id) in ('service', 'technical')
      then 'explicit_non_employee_identity'
  end as review_reason
from admin.app_user au
where (au.organization_id is null
       and not exists (select 1 from admin.user_organization uo where uo.user_id = au.user_id and uo.status = true))
   or (au.auth_user_id is not null and not exists (select 1 from auth.users u where u.id = au.auth_user_id))
   or (au.auth_user_id is not null and (select count(*) from admin.app_user x where x.auth_user_id = au.auth_user_id) > 1)
   or coalesce((select u.raw_app_meta_data ->> 'non_employee' from auth.users u where u.id = au.auth_user_id), 'false') = 'true'
   or (select u.raw_app_meta_data ->> 'account_kind' from auth.users u where u.id = au.auth_user_id) in ('service', 'technical')
order by au.user_id;
