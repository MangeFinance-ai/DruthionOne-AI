-- Druthion One -- READ-ONLY preview of the data the 20261006 migrations and the proposed repair would touch.
-- Every statement is a SELECT. Run it against production first; it changes nothing. Counts and ids only -- no names, emails or tokens.
--   supabase db query --linked -f supabase/repairs/20261006_role_repair_preview.sql     (or paste into the SQL editor)
-- Nothing here is applied by any migration: the DTS_CORE_ADMIN revocation and the EMPLOYEE backfill are separate, approval-gated repairs.

-- (Re-keyed for the Auth-UUID model: admin.app_user no longer exists after the 20261007 cutover, so every check below is by auth.users.id / wfo_employee.auth_user_id.)

-- P1. Usable Auth users that hold no membership, no role and no employee record (orphan logins)
select 'P1 usable auth user with no membership, role or employee' as check, count(*) as n
from auth.users u where u.deleted_at is null and (u.banned_until is null or u.banned_until <= now())
  and not exists (select 1 from admin.user_organization uo where uo.auth_user_id = u.id)
  and not exists (select 1 from admin.user_role ur where ur.auth_user_id = u.id)
  and not exists (select 1 from wfo.wfo_employee e where e.auth_user_id = u.id);

-- P2. Active memberships whose Auth user is missing or deleted
select 'P2 active membership whose auth user is missing or deleted' as check, count(*) as n
from admin.user_organization uo left join auth.users u on u.id = uo.auth_user_id
where uo.status = true and (u.id is null or u.deleted_at is not null);

-- P3. Employee rows with no login, and employee logins that match no Auth user
select 'P3a employee row with no auth_user_id' as check, count(*) as n from wfo.wfo_employee e where e.auth_user_id is null
union all
select 'P3b employee auth_user_id with no Auth user', count(*) from wfo.wfo_employee e where e.auth_user_id is not null and not exists (select 1 from auth.users u where u.id = e.auth_user_id);

-- P4. Role / membership rows with no Auth identity
select 'P4a user_role with no Auth user' as check, count(*) as n from admin.user_role ur where not exists (select 1 from auth.users u where u.id = ur.auth_user_id)
union all
select 'P4b user_organization with no Auth user', count(*) from admin.user_organization uo where not exists (select 1 from auth.users u where u.id = uo.auth_user_id);

-- P5. Role assignments whose role is not enabled for the organization / has no role_application / grants outside its application
select 'P5a active user_role with no active organization_role (global role)' as check, count(distinct (ur.auth_user_id, ur.organization_id, ur.role_id)) as n
from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.organization_id is null and r.role_code not in ('ADMIN')
where ur.status and not exists (select 1 from admin.organization_role oro where oro.organization_id = ur.organization_id and oro.role_id = ur.role_id and oro.status)
union all
select 'P5b active role with no active role_application', count(*) from admin.role r where r.status and not exists (select 1 from admin.role_application ra where ra.role_id = r.role_id and ra.status)
union all
select 'P5c active grants on an interface outside the role''s application (excl. ADMIN, PLATFORM_ADMINISTRATOR)', count(*)
from admin.role r join admin.role_interface_privilege p on p.role_id = r.role_id and p.status join admin.application_interface ai on ai.interface_id = p.interface_id
where r.role_code not in ('ADMIN','PLATFORM_ADMINISTRATOR') and ai.application_id <> r.application_id;

-- P6. user_role rows left ACTIVE after the role grant behind them was revoked, or never granted
select 'P6 active user_role row with no active ALLOW grant behind it' as check, count(*) as n
from admin.user_role ur where ur.status and not exists (
  select 1 from admin.role_interface_privilege p where p.role_id = ur.role_id and p.interface_id = ur.interface_id and p.status and p.effect = 'ALLOW');

-- P7. Organization administrators missing ORG_ADMIN, and the DTS_CORE_ADMIN assignments that look AUTOMATIC
-- (written in the same statement as the holder's ORG_ADMIN rows and recorded by an access_change_audit ASSIGN for the role).
select 'P7a DTS_CORE_ADMIN holder-orgs' as check, count(*) as n from (select distinct ur.auth_user_id, ur.organization_id from admin.user_role ur join admin.role r on r.role_id = ur.role_id where r.role_code = 'DTS_CORE_ADMIN' and ur.status) x
union all
select 'P7b ...of which provably automatic (same created_at as ORG_ADMIN row + audit ASSIGN for the role)', count(*) from (
  select distinct ur.auth_user_id, ur.organization_id
  from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'DTS_CORE_ADMIN' and ur.status
  where exists (select 1 from admin.user_role ur2 join admin.role r2 on r2.role_id = ur2.role_id and r2.role_code = 'ORG_ADMIN'
                where ur2.auth_user_id = ur.auth_user_id and ur2.organization_id = ur.organization_id and ur2.created_at = ur.created_at)
    and exists (select 1 from admin.access_change_audit a where a.role_id = r.role_id and a.organization_id = ur.organization_id and a.action = 'ASSIGN' and a.created_at = ur.created_at)) y
union all
select 'P7c organization administrators (ORG_ADMIN holders)', count(*) from (select distinct ur.auth_user_id, ur.organization_id from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' where ur.status) z;

-- P8. Employee persona: people with a login in an organization where WFO is provisioned but who hold no EMPLOYEE role,
-- and whether EMPLOYEE is enabled for that organization (the repair would enable it only where WFO is provisioned).
select 'P8a login-holding employees without EMPLOYEE where WFO is effectively provisioned' as check, count(*) as n
from wfo.wfo_employee e
join admin.application wa on wa.application_code = 'WFO'
where e.auth_user_id is not null and admin.fn_effective_organization_application(e.organization_id, wa.application_id)
  and not exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'EMPLOYEE' and r.organization_id is null
                  where ur.auth_user_id = e.auth_user_id and ur.organization_id = e.organization_id and ur.status)
union all
select 'P8b organizations with WFO provisioned and EMPLOYEE not enabled', count(*)
from admin.organization o join admin.application wa on wa.application_code = 'WFO'
where o.status and admin.fn_effective_organization_application(o.organization_id, wa.application_id)
  and not exists (select 1 from admin.organization_role oro join admin.role r on r.role_id = oro.role_id and r.role_code = 'EMPLOYEE' and r.organization_id is null where oro.organization_id = o.organization_id and oro.status);

-- P9. Application administrators missing the role their application configures (org admins in orgs where the app is provisioned)
select 'P9 ORG_ADMIN holder lacking a configured app-admin role for a provisioned application' as check, count(*) as n from (
  select distinct ur.auth_user_id, ur.organization_id, a.application_id
  from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and ur.status
  join admin.application a on a.default_admin_role_code is not null and a.status
  where admin.fn_effective_organization_application(ur.organization_id, a.application_id)
    and not exists (select 1 from admin.user_role ur2 join admin.role r2 on r2.role_id = ur2.role_id and r2.role_code = a.default_admin_role_code and r2.organization_id is null
                    where ur2.auth_user_id = ur.auth_user_id and ur2.organization_id = ur.organization_id and ur2.status)) q;

-- P10. What 20261006140000 would change for the three persona roles (inserts / reactivations / deactivations), by role.
-- (Run AFTER reading the migration's matrix; the counts below are computed from the live tables only for HRADMIN's deactivations.)
select 'P10 HRADMIN active grants today (all would be replaced by the spec matrix)' as check, count(*) as n
from admin.role_interface_privilege p join admin.role r on r.role_id = p.role_id and r.role_code = 'HRADMIN' and r.organization_id is null where p.status;
