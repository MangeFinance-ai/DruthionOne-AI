-- Read-only. Who holds each of the four role-assignment screens (active rows). Expected after file 22: DTS_CORE_ADMIN, ORG_ADMIN, and the legacy role ADMIN (deliberately untouched, owner to confirm).
select ai.interface_code, r.role_code, string_agg(p.privilege_code, ', ' order by p.privilege_code) as privileges
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id
  and ai.interface_code in ('USER_ROLES','ACCESS_ASSIGNMENTS','ACCESS_USER_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS')
join admin.privilege p on p.privilege_id = rip.privilege_id
where rip.status = true
group by 1, 2 order by 1, 2;
