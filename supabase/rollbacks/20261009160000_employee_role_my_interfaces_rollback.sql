-- Rollback for 20261009160000: removes exactly the 18 rows it inserted (the precondition guaranteed EMPLOYEE had none on these interfaces beforehand). Leaves the original MY_LEAVE / MY_TIMESHEET rows alone.
begin;
delete from admin.role_interface_privilege rip using admin.role r, admin.application_interface i, admin.privilege p
 where rip.role_id = r.role_id and r.role_code = 'EMPLOYEE' and r.organization_id is null
   and rip.interface_id = i.interface_id and rip.privilege_id = p.privilege_id
   and (i.interface_code, p.privilege_code) in (values
     ('WFO_DASHBOARD','READ'),('WFO_MY_PROFILE','READ'),('WFO_MY_PROFILE','UPDATE'),('WFO_MY_PERSONAL','READ'),('WFO_MY_PERSONAL','UPDATE'),
     ('WFO_MY_CONTACT','READ'),('WFO_MY_CONTACT','UPDATE'),('WFO_MY_SKILL','CREATE'),('WFO_MY_SKILL','READ'),('WFO_MY_SKILL','UPDATE'),
     ('WFO_MY_CERTIFICATION','CREATE'),('WFO_MY_CERTIFICATION','READ'),('WFO_MY_CERTIFICATION','UPDATE'),
     ('WFO_MY_RESUME','CREATE'),('WFO_MY_RESUME','READ'),('WFO_MY_RESUME','UPDATE'),('WFO_MY_TASK','CREATE'),('WFO_MY_TASK','READ'));
notify pgrst, 'reload schema';
commit;
