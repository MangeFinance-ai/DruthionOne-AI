-- Rollback for 20260929100500_access_control_child_interfaces.sql
--
-- Removes the five Access Control child interfaces and un-parents IMPERSONATION.
--
-- ⚠️ RUNNING THIS RETURNS /admin/access-control TO "You don't have access to any Access Control
--    section." FOR EVERYONE, PLATFORM ROOT INCLUDED. Every tab on that page is gated on one of
--    these five interface codes, and Root's implicit authority iterates the interfaces that
--    EXIST -- so deleting the rows does not merely revoke a grant, it removes the thing a grant
--    could be about. That is the outage 20260929100500 exists to fix.

begin;

-- Grants and assignments naming the children must go first: user_role and
-- role_interface_privilege both reference interface_id.
delete from admin.user_role ur
using admin.application_interface ai
where ai.interface_id = ur.interface_id
  and ai.interface_code in ('ACCESS_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS','ACCESS_USER_ASSIGNMENTS','ACCESS_EFFECTIVE_ACCESS','ACCESS_DATA_ACCESS');

delete from admin.role_interface_privilege rip
using admin.application_interface ai
where ai.interface_id = rip.interface_id
  and ai.interface_code in ('ACCESS_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS','ACCESS_USER_ASSIGNMENTS','ACCESS_EFFECTIVE_ACCESS','ACCESS_DATA_ACCESS');

delete from admin.application_interface
where interface_code in ('ACCESS_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS','ACCESS_USER_ASSIGNMENTS','ACCESS_EFFECTIVE_ACCESS','ACCESS_DATA_ACCESS');

-- IMPERSONATION itself is 20260929100000's row, not this migration's -- only the parent link
-- set by PART 2 is undone here. Deleting the interface belongs to that migration's rollback.
update admin.application_interface
set parent_interface_id = null,
    updated_at = now()
where interface_code = 'IMPERSONATION';

commit;

notify pgrst, 'reload schema';
