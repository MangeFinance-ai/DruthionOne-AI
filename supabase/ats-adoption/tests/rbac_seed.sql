-- LOCAL ONLY. Seed and short stand-ins for the live access functions (see rbac_stubs.sql). Runs after the live auto-enablement migration.
insert into admin.application values (2,'ROOT','DTS_CORE_ADMIN',true),(4,'MFIN','MFIN_ADMIN',true),(5,'WFO','WFO_ADMIN',true),(6,'DRUTHI','DRUTHIAI_ADMIN',true);
insert into admin.application_module values (10,2,'ROOT_M',true),(11,4,'MFIN_M',true),(12,4,'MFIN_PAYROLL',true),(13,5,'WFO_M',true),(14,6,'DR_M',true);
insert into admin.application_interface (application_id, module_id, interface_code) values
  (2,10,'USER_ROLES'),(2,10,'USER_CREATION_REQUESTS'),(2,10,'PRIVILEGES'),(2,10,'APPLICATIONS'),(2,10,'FOUNDATION'),(2,10,'ROLE_INTERFACES'),
  (4,11,'MFIN_X'),(4,12,'MFIN_MONTHLY_PAYROLL'),(5,13,'WFO_A'),(5,13,'WFO_MY_PAYSLIPS'),(6,14,'DR_ONE');
insert into admin.privilege (privilege_code) select unnest(array['CREATE','READ','UPDATE','DELETE','FULL_ACCESS','APPROVE','PUBLISH','DOWNLOAD','IMPORT','EXPORT']);
insert into admin.role (role_code, application_id, org_assignable) values ('DTS_CORE_ADMIN',2,false),('ORG_ADMIN',2,false),('MFIN_ADMIN',4,true),('WFO_ADMIN',5,true),
  ('DRUTHIAI_ADMIN',6,true),('PAYROLL_ADMIN',4,false),('EMPLOYEE',5,true);
insert into admin.role_application select role_id, application_id from admin.role;
-- grants as production has them today (partial): MFIN_ADMIN lacks the payroll screen; ORG_ADMIN has explicit CRUD on some screens only
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id)
  select r.role_id, i.interface_id, p.privilege_id from admin.role r, admin.application_interface i, admin.privilege p
  where r.role_code = 'MFIN_ADMIN' and i.interface_code = 'MFIN_X' and p.privilege_code in ('FULL_ACCESS','APPROVE');
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id)
  select r.role_id, i.interface_id, p.privilege_id from admin.role r, admin.application_interface i, admin.privilege p
  where r.role_code = 'ORG_ADMIN' and i.interface_code in ('USER_ROLES') and p.privilege_code in ('READ','CREATE');
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id)
  select r.role_id, i.interface_id, p.privilege_id from admin.role r, admin.application_interface i, admin.privilege p
  where r.role_code = 'PAYROLL_ADMIN' and i.interface_code = 'MFIN_MONTHLY_PAYROLL' and p.privilege_code in ('READ','CREATE','UPDATE','APPROVE','PUBLISH','DOWNLOAD','EXPORT');

insert into admin.organization values (178,'DTS LLC',true,null),(180,'Org 180',true,null),(190,'No MFIN',true,null);
insert into admin.organization_application values (178,2,true),(178,4,true),(178,5,true),(180,2,true),(180,4,true),(180,5,true),(180,6,true),(190,2,true),(190,5,true);
update admin.role set org_assignable = true where role_code in ('MFIN_ADMIN','WFO_ADMIN','DRUTHIAI_ADMIN','EMPLOYEE');  -- fires the live auto-enablement trigger

-- short stand-ins for the live access functions
create function admin.fn_assign_access(p_users uuid[], p_orgs bigint[], p_role bigint) returns jsonb language plpgsql security definer set search_path = admin, pg_temp as $f$
declare u uuid; o bigint; n int; t int := 0;
begin
  foreach o in array p_orgs loop foreach u in array p_users loop
    insert into admin.user_role (auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by_auth_user_id)
    select distinct u, p_role, o, ai.application_id, ai.module_id, ai.interface_id, true, auth.uid()
    from admin.role_interface_privilege rip join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.status
    join admin.application_module am on am.module_id = ai.module_id and am.status
    join admin.organization_application oa on oa.organization_id = o and oa.application_id = ai.application_id and oa.status
    join admin.role_application ra on ra.role_id = p_role and ra.application_id = ai.application_id and ra.status
    where rip.role_id = p_role and rip.status and rip.effect = 'ALLOW'
      and not exists (select 1 from admin.user_role x where x.auth_user_id = u and x.organization_id = o and x.role_id = p_role and x.interface_id = ai.interface_id);
    get diagnostics n = row_count; t := t + n;
  end loop; end loop;
  return jsonb_build_object('rows_created', t);
end $f$;
create function admin.fn_grant_application_admin_access_core(p_org bigint, p_app bigint) returns jsonb language plpgsql security definer set search_path = admin, pg_temp as $f$
declare v_code text; v_role bigint; v_ids uuid[];
begin
  select default_admin_role_code into v_code from admin.application where application_id = p_app;
  if v_code is null then return jsonb_build_object('note','no admin role'); end if;
  select role_id into v_role from admin.role where role_code = v_code and organization_id is null and status;
  insert into admin.organization_role (organization_id, role_id, status) select p_org, v_role, true where not exists (select 1 from admin.organization_role where organization_id = p_org and role_id = v_role);
  select array_agg(distinct ur.auth_user_id) into v_ids from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' where ur.organization_id = p_org and ur.status;
  if v_ids is null then return jsonb_build_object('note','no org admin yet'); end if;
  return admin.fn_assign_access(v_ids, array[p_org], v_role);
end $f$;
-- onboarding stand-in: org, applications, first admin as ORG_ADMIN, then the grant core per application (what fn_onboard_organization does, live)
create function admin.fn_onboard_organization(p_org bigint, p_name text, p_apps bigint[], p_admin uuid) returns void language plpgsql security definer set search_path = admin, pg_temp as $f$
declare a bigint;
begin
  insert into admin.organization (organization_id, organization_name) values (p_org, p_name);
  foreach a in array p_apps loop insert into admin.organization_application (organization_id, application_id, status) values (p_org, a, true); end loop;
  insert into admin.app_user (auth_user_id) values (p_admin) on conflict do nothing;
  insert into admin.user_organization (auth_user_id, organization_id, status) values (p_admin, p_org, true);
  perform admin.fn_assign_access(array[p_admin], array[p_org], (select role_id from admin.role where role_code = 'ORG_ADMIN'));
  foreach a in array p_apps loop perform admin.fn_grant_application_admin_access_core(p_org, a); end loop;
end $f$;
create function admin.fn_remove_access(p_user uuid, p_org bigint, p_role bigint) returns void language sql as $f$
  delete from admin.user_role where auth_user_id = p_user and organization_id = p_org and role_id = p_role $f$;
create function admin.fn_save_role_grants(p_role bigint, p_delete_ids bigint[]) returns void language sql as $f$
  delete from admin.role_interface_privilege where role_id = p_role and role_interface_privilege_id = any (p_delete_ids) $f$;
create function admin.fn_delete_organization_cascade(p_org bigint) returns void language plpgsql as $f$
begin
  delete from admin.user_role where organization_id = p_org; delete from admin.organization_role where organization_id = p_org;
  delete from admin.user_organization where organization_id = p_org; delete from admin.organization_application where organization_id = p_org;
  delete from admin.organization where organization_id = p_org;
end $f$;

-- people, assigned the way production holds them today (no triggers of file 24 yet): org admins with ORG_ADMIN rows only on screens it holds
insert into admin.app_user (auth_user_id) values ('00000000-0000-0000-0000-0000000000a1'),('00000000-0000-0000-0000-0000000000b2'),('00000000-0000-0000-0000-0000000000c3'),('00000000-0000-0000-0000-0000000000d4');
insert into admin.user_organization values ('00000000-0000-0000-0000-0000000000a1',178,true),('00000000-0000-0000-0000-0000000000b2',180,true),
  ('00000000-0000-0000-0000-0000000000c3',178,true),('00000000-0000-0000-0000-0000000000d4',190,true);
select admin.fn_assign_access(array['00000000-0000-0000-0000-0000000000a1'::uuid], array[178::bigint], (select role_id from admin.role where role_code='ORG_ADMIN'));
select admin.fn_assign_access(array['00000000-0000-0000-0000-0000000000b2'::uuid], array[180::bigint], (select role_id from admin.role where role_code='ORG_ADMIN'));
select admin.fn_assign_access(array['00000000-0000-0000-0000-0000000000d4'::uuid], array[190::bigint], (select role_id from admin.role where role_code='ORG_ADMIN'));
select admin.fn_assign_access(array['00000000-0000-0000-0000-0000000000a1'::uuid,'00000000-0000-0000-0000-0000000000c3'::uuid], array[178::bigint], (select role_id from admin.role where role_code='MFIN_ADMIN'));
