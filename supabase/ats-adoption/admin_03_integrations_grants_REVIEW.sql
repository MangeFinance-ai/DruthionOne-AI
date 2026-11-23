-- REVIEW FILE — NOT a migration: grants are never changed in migrations.
-- Proposed grants on the INTEGRATIONS screen (admin_03_integrations_PROPOSED.sql). Apply
-- only after that file, and only once the decision below has been made.
--
-- THE DECISION: organization administrators manage their own organization's connections;
-- the system administrator can manage any organization's.
--
--   ORG_ADMIN  CREATE, READ, UPDATE, DELETE
--     READ shows what is connected. UPDATE connects and re-tests. DELETE disconnects.
--     Privileges are evaluated per organization (fn_has_interface_privilege_in_org), so an
--     organization administrator acts only where they hold ORG_ADMIN.
--   ADMIN      FULL_ACCESS
--     The system administrator. Listed explicitly rather than relying on the administrator
--     bypass, whose state in production differs between the repository's documents.
--
-- ⚠️ A STRIPE KEY CAN MOVE MONEY. Whoever holds UPDATE here can connect the organization's
--    Stripe account. Grant it to people who would be trusted with that key directly.
--
-- Idempotent: every insert is guarded by `not exists`.

begin;

insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'INTEGRATIONS'
join admin.application a on a.application_id = ai.application_id and a.application_code = 'ROOT'
cross join admin.privilege p
where r.role_code = 'ORG_ADMIN' and r.status = true
  and p.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
  and not exists (
    select 1 from admin.role_interface_privilege x
    where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);

insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'INTEGRATIONS'
join admin.application a on a.application_id = ai.application_id and a.application_code = 'ROOT'
cross join admin.privilege p
where r.role_code = 'ADMIN' and r.status = true
  and p.privilege_code = 'FULL_ACCESS'
  and not exists (
    select 1 from admin.role_interface_privilege x
    where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);

-- Expect ORG_ADMIN: CREATE, DELETE, READ, UPDATE and ADMIN: FULL_ACCESS.
select r.role_code, p.privilege_code
from admin.role_interface_privilege rip
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'INTEGRATIONS'
join admin.role r on r.role_id = rip.role_id
join admin.privilege p on p.privilege_id = rip.privilege_id
order by r.role_code, p.privilege_code;

commit;
