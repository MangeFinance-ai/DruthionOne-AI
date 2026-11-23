-- Druthion One -- READ-ONLY preview of the WFO employee backfill (migration 20261007110000). Joins by EXACT Auth UUID only -- never by email.
-- Run: supabase db query --linked -f supabase/repairs/20261007_wfo_employee_backfill_preview.sql
-- One row per ACTIVE app_user: matched / missing, Auth state, organization, membership, roles, source profile, proposed employee fields, and any conflict.
-- A conflict (same Auth UUID already on an employee of ANOTHER organization, or the same work email on a different employee of the SAME organization) aborts the migration.
select
  au.user_id,
  au.auth_user_id,
  case when exists (select 1 from wfo.wfo_employee e where e.auth_user_id = au.auth_user_id and e.organization_id = au.organization_id) then 'MATCHED' else 'MISSING' end as employee_state,
  case when u.id is null then 'NO AUTH USER' when u.deleted_at is not null then 'DELETED' when u.banned_until > now() then 'BANNED' else 'ACTIVE' end as auth_state,
  au.organization_id,
  (select o.organization_name from admin.organization o where o.organization_id = au.organization_id) as organization_name,
  (select count(*) from admin.user_organization uo where uo.auth_user_id = au.auth_user_id and uo.status) as active_memberships,
  (select string_agg(distinct r.role_code, ', ' order by r.role_code) from admin.user_role ur join admin.role r on r.role_id = ur.role_id where ur.auth_user_id = au.auth_user_id and ur.status) as roles,
  (select count(*) from admin.user_role ur join admin.role r on r.role_id = ur.role_id where ur.auth_user_id = au.auth_user_id and ur.status and r.role_code = 'MFINADMIN') as mfinadmin_rows,
  au.first_name as src_first_name, au.last_name as src_last_name, au.display_name as src_display_name, au.email as src_login_email, au.work_email as src_work_email, (au.phone is not null) as has_phone,
  (au.profile_image_path is not null) as has_profile_image,
  coalesce(nullif(btrim(au.first_name), ''), split_part(au.display_name, ' ', 1)) as proposed_first_name,
  coalesce(nullif(btrim(au.last_name), ''), nullif(btrim(substr(au.display_name, length(split_part(au.display_name, ' ', 1)) + 1)), ''), '(not provided)') as proposed_last_name,
  coalesce(nullif(btrim(au.work_email), ''), au.email) as proposed_work_email,
  case when nullif(btrim(au.work_email), '') is null then 'login email (work email was null)' else 'work email' end as work_email_source,
  case when au.status then 'active' else 'suspended' end as proposed_employment_status,
  'employee' as proposed_employment_type,
  null::date as proposed_hire_date,
  '(assigned by wfo.fn_wfo_employee_assign_number: next of the organization counter)' as proposed_employee_number,
  (select string_agg(e2.employee_id::text || ' org ' || e2.organization_id, '; ') from wfo.wfo_employee e2 where e2.auth_user_id = au.auth_user_id and e2.organization_id is distinct from au.organization_id) as conflict_same_uuid_other_org,
  (select string_agg(e3.employee_id::text, '; ') from wfo.wfo_employee e3 where e3.organization_id = au.organization_id and lower(e3.work_email) = lower(coalesce(nullif(btrim(au.work_email), ''), au.email)) and e3.auth_user_id is distinct from au.auth_user_id) as conflict_same_work_email
from admin.app_user au
left join auth.users u on u.id = au.auth_user_id
where au.status
order by employee_state desc, au.user_id;
