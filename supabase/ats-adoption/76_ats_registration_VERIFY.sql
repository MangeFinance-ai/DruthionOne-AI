-- READ-ONLY verification of 76_ats_registration_PROPOSED.sql. Every row: check, result (OK / FAIL), detail.
-- Run it right after 76: the org-admin checks also use app_audit.org_admin_access_log, so a person who was legitimately
-- demoted later will show FAIL here (that is a report for a human, not a defect of 76).
with
r as (select role_id, role_code, is_platform_protected from admin.role where application_id = 11 and organization_id is null and status),
i as (select * from admin.application_interface where application_id = 11 and status),
o as (select organization_id from admin.organization where status),
cell(role_code, iface, letters) as (values
  ('ATS_RECRUITING_MANAGER','ATS_DASHBOARD','R'),('ATS_RECRUITER','ATS_DASHBOARD','R'),('ATS_ACCOUNT_MANAGER','ATS_DASHBOARD','R'),
  ('ATS_INTERVIEWER','ATS_DASHBOARD','R'),('ATS_HANDOFF_OFFICER','ATS_DASHBOARD','R'),('ATS_VIEWER','ATS_DASHBOARD','R'),
  ('ATS_RECRUITING_MANAGER','ATS_CANDIDATE','CRU'),('ATS_RECRUITER','ATS_CANDIDATE','CRU'),('ATS_ACCOUNT_MANAGER','ATS_CANDIDATE','R'),
  ('ATS_INTERVIEWER','ATS_CANDIDATE','R'),('ATS_HANDOFF_OFFICER','ATS_CANDIDATE','R'),('ATS_VIEWER','ATS_CANDIDATE','R'),
  ('ATS_RECRUITING_MANAGER','ATS_OPENING','CRU'),('ATS_RECRUITER','ATS_OPENING','R'),('ATS_ACCOUNT_MANAGER','ATS_OPENING','CRU'),('ATS_VIEWER','ATS_OPENING','R'),
  ('ATS_RECRUITING_MANAGER','ATS_PIPELINE','CRU'),('ATS_RECRUITER','ATS_PIPELINE','CRU'),('ATS_ACCOUNT_MANAGER','ATS_PIPELINE','R'),
  ('ATS_HANDOFF_OFFICER','ATS_PIPELINE','R'),('ATS_VIEWER','ATS_PIPELINE','R'),
  ('ATS_RECRUITING_MANAGER','ATS_OFFER','CRUA'),('ATS_RECRUITER','ATS_OFFER','CRU'),('ATS_ACCOUNT_MANAGER','ATS_OFFER','R'),('ATS_HANDOFF_OFFICER','ATS_OFFER','R'),
  ('ATS_RECRUITING_MANAGER','ATS_HANDOFF','R'),('ATS_HANDOFF_OFFICER','ATS_HANDOFF','RA'),
  ('ATS_RECRUITING_MANAGER','ATS_SUBMISSION','CRU'),('ATS_RECRUITER','ATS_SUBMISSION','CRU'),('ATS_ACCOUNT_MANAGER','ATS_SUBMISSION','R'),
  ('ATS_RECRUITING_MANAGER','ATS_INTERVIEW','CRU'),('ATS_RECRUITER','ATS_INTERVIEW','CRU'),('ATS_ACCOUNT_MANAGER','ATS_INTERVIEW','R'),('ATS_INTERVIEWER','ATS_INTERVIEW','RU'),
  ('ATS_RECRUITING_MANAGER','ATS_VENDOR','CRU'),('ATS_RECRUITER','ATS_VENDOR','R'),('ATS_ACCOUNT_MANAGER','ATS_VENDOR','R'),
  ('ATS_RECRUITING_MANAGER','ATS_REPORT','R'),('ATS_RECRUITER','ATS_REPORT','R'),('ATS_ACCOUNT_MANAGER','ATS_REPORT','R'),('ATS_VIEWER','ATS_REPORT','R')),
-- the 125 expected rows: 70 matrix rows + ATS_ADMIN x 11 interfaces x (FULL_ACCESS + the 4 FULL_ACCESS does not expand to on live:
-- PUBLISH, DOWNLOAD, IMPORT, EXPORT -- live WFO_ADMIN rows 2026-11-13)
exp_grant(role_code, iface, priv) as (
  select c.role_code, c.iface, case l when 'C' then 'CREATE' when 'R' then 'READ' when 'U' then 'UPDATE' when 'A' then 'APPROVE' end
  from cell c cross join lateral unnest(string_to_array(c.letters, null)) l
  union all
  select 'ATS_ADMIN', x.iface, p.priv
  from (values ('ATS_DASHBOARD'),('ATS_CANDIDATE'),('ATS_OPENING'),('ATS_PIPELINE'),('ATS_OFFER'),('ATS_HANDOFF'),('ATS_SUBMISSION'),
               ('ATS_INTERVIEW'),('ATS_VENDOR'),('ATS_REPORT'),('ATS_SETUP')) x(iface)
  cross join (values ('FULL_ACCESS'),('PUBLISH'),('DOWNLOAD'),('IMPORT'),('EXPORT')) p(priv)),
act_grant(role_code, iface, priv) as (
  select r.role_code, ai.interface_code, p.privilege_code
  from admin.role_interface_privilege x join r using (role_id)
  join admin.application_interface ai on ai.interface_id = x.interface_id
  join admin.privilege p on p.privilege_id = x.privilege_id
  where x.effect = 'ALLOW' and x.status
  union  -- any grant from ANY role on an ATS interface counts as extra unless expected
  select ro.role_code, ai.interface_code, p.privilege_code
  from admin.role_interface_privilege x join admin.application_interface ai on ai.interface_id = x.interface_id and ai.application_id = 11
  join admin.role ro on ro.role_id = x.role_id join admin.privilege p on p.privilege_id = x.privilege_id
  where x.effect = 'ALLOW' and x.status),
exp_iface(code, typ, parent, route, ckey, ord, mod) as (values
  ('ATS_DASHBOARD','PAGE',null,'/dtsats','ats.home',10,'ATS_RECRUITING'),
  ('ATS_CANDIDATE','PAGE',null,'/dtsats/candidates','ats.candidates',20,'ATS_RECRUITING'),
  ('ATS_OPENING','PAGE',null,'/dtsats/openings','ats.openings',30,'ATS_RECRUITING'),
  ('ATS_PIPELINE','PAGE',null,'/dtsats/pipeline','ats.pipeline',40,'ATS_RECRUITING'),
  ('ATS_OFFER','TAB','ATS_PIPELINE','/dtsats/pipeline/offers','ats.offers',41,'ATS_RECRUITING'),
  ('ATS_HANDOFF','TAB','ATS_PIPELINE','/dtsats/pipeline/handoff','ats.handoff',42,'ATS_RECRUITING'),
  ('ATS_SUBMISSION','PAGE',null,'/dtsats/submissions','ats.submissions',50,'ATS_RECRUITING'),
  ('ATS_INTERVIEW','PAGE',null,'/dtsats/interviews','ats.interviews',60,'ATS_RECRUITING'),
  ('ATS_VENDOR','PAGE',null,'/dtsats/vendors','ats.vendors',70,'ATS_VENDORS'),
  ('ATS_REPORT','PAGE',null,'/dtsats/reports','ats.reports',80,'ATS_REPORTS_SETUP'),
  ('ATS_SETUP','PAGE',null,'/dtsats/setup','ats.setup',90,'ATS_REPORTS_SETUP')),
ats_admin as (select role_id from r where role_code = 'ATS_ADMIN'),
-- every (person, org) that fn_org_admin_apply gave ATS_ADMIN, plus every current active org admin
admins as (
  select distinct (l.key ->> 'auth_user_id')::uuid auth_user_id, (l.key ->> 'organization_id')::bigint organization_id
  from app_audit.org_admin_access_log l where l.kind = 'user_role_added' and (l.key ->> 'role_id')::bigint = (select role_id from ats_admin)
  union
  select a.auth_user_id, a.organization_id from admin.fn_org_admin_active_admins() a
  where exists (select 1 from admin.organization_application oa where oa.organization_id = a.organization_id and oa.application_id = 11 and oa.status))
select 'interfaces_11' as check, case when (select count(*) from i) = 11 then 'OK' else 'FAIL' end as result, (select count(*) from i)::text as detail
union all
select 'interface_' || e.code,
  case when ai.interface_id is not null and ai.interface_type = e.typ and ai.route is not distinct from e.route and ai.component_key is not distinct from e.ckey
        and ai.display_order = e.ord and ai.is_navigable and pa.interface_code is not distinct from e.parent and m.module_code = e.mod then 'OK' else 'FAIL' end,
  coalesce(ai.interface_type || ' ' || coalesce(pa.interface_code, '-') || ' ' || coalesce(ai.route, '<null>') || ' ' || coalesce(ai.component_key, '<null>') || ' ' || ai.display_order || ' ' || m.module_code, 'missing')
from exp_iface e left join i ai on ai.interface_code = e.code
left join admin.application_interface pa on pa.interface_id = ai.parent_interface_id
left join admin.application_module m on m.module_id = ai.module_id
union all
select 'roles_7', case when (select count(*) from r) = 7 then 'OK' else 'FAIL' end, (select string_agg(role_code, ',' order by role_code) from r)
union all
select 'protected_flag_' || r.role_code, case when r.is_platform_protected = (r.role_code = 'ATS_ADMIN') then 'OK' else 'FAIL' end, r.is_platform_protected::text from r
union all
select 'role_application_7', case when (select count(*) from admin.role_application ra join r using (role_id) where ra.application_id = 11 and ra.status) = 7 then 'OK' else 'FAIL' end, ''
union all
select 'grant_missing', case when count(*) = 0 then 'OK' else 'FAIL' end, coalesce(string_agg(role_code || ' ' || iface || ' ' || priv, '; '), '')
from (select * from exp_grant except select * from act_grant) m
union all
select 'grant_extra', case when count(*) = 0 then 'OK' else 'FAIL' end, coalesce(string_agg(role_code || ' ' || iface || ' ' || priv, '; '), '')
from (select * from act_grant except select * from exp_grant) x
union all
select 'default_admin_role_code', case when (select default_admin_role_code from admin.application where application_id = 11) = 'ATS_ADMIN' then 'OK' else 'FAIL' end, ''
union all
select 'org_application_per_active_org', case when not exists (select 1 from o where (select count(*) from admin.organization_application x where x.organization_id = o.organization_id and x.application_id = 11 and x.status) <> 1) then 'OK' else 'FAIL' end,
   (select count(*) from admin.organization_application where application_id = 11 and status)::text || ' rows / ' || (select count(*) from o) || ' orgs'
union all
select 'org_role_per_org_per_role', case when not exists (select 1 from o cross join r where not exists (select 1 from admin.organization_role x where x.organization_id = o.organization_id and x.role_id = r.role_id and x.status)) then 'OK' else 'FAIL' end,
   (select count(*) from admin.organization_role x join r using (role_id) where x.status)::text
union all
select 'org_admin_has_ATS_ADMIN_' || a.organization_id || '_' || a.auth_user_id,
   case when not exists (select 1 from i
          where admin.fn_is_valid_user_role_assignment(a.auth_user_id, (select role_id from ats_admin), a.organization_id, 11, i.module_id, i.interface_id)
            and not exists (select 1 from admin.user_role ur where ur.auth_user_id = a.auth_user_id and ur.organization_id = a.organization_id
                              and ur.role_id = (select role_id from ats_admin) and ur.interface_id = i.interface_id and ur.status))
        and exists (select 1 from admin.fn_org_admin_active_admins(a.organization_id) x where x.auth_user_id = a.auth_user_id) then 'OK' else 'FAIL' end,
   case when exists (select 1 from admin.fn_org_admin_active_admins(a.organization_id) x where x.auth_user_id = a.auth_user_id) then '' else 'no longer an active org admin' end
from admins a
union all
select 'org_admin_count', case when (select count(*) from admins) > 0 then 'OK' else 'FAIL' end,
   (select count(*) from admins)::text || ' (person, org) pair(s); 0 means the per-admin checks above prove nothing';
