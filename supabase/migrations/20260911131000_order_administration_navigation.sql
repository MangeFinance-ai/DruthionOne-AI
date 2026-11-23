begin;

update admin.application_interface ai
set display_order = ordering.display_order
from (
  values
    ('ORGANIZATIONS', 10),
    ('APPLICATIONS', 20),
    ('ORGANIZATION_APPLICATIONS', 30),
    ('APPLICATION_MODULES', 40),
    ('APPLICATION_INTERFACES', 50),
    ('APP_USERS', 60),
    ('LOCATIONS', 70),
    ('ROLES', 80),
    ('PRIVILEGES', 90),
    ('ROLE_INTERFACES', 100),
    ('USER_ROLES', 110),
    ('ACCESS_CONTROL', 120)
) as ordering(interface_code, display_order)
where ai.interface_code = ordering.interface_code
  and ai.application_id = (select application_id from admin.application where application_code = 'ROOT');

commit;
