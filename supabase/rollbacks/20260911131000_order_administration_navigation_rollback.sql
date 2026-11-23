update admin.application_interface
set display_order = 0
where application_id = (select application_id from admin.application where application_code = 'ROOT')
  and interface_code in ('ROLES', 'PRIVILEGES', 'ROLE_INTERFACES', 'USER_ROLES', 'ACCESS_CONTROL');
