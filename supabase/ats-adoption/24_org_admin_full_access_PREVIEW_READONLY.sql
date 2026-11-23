-- READ-ONLY. Run BEFORE file 24: exact numbers for what it would add, per role, and where org admins gain a privilege they lack today. Writes nothing.
-- It repeats the rule of file 24 with the same two lists; if you change a list in file 24, change it here.
with excl_roles as (select array['DTS_CORE_ADMIN']::text[] as c),
excl_if as (select array['PRIVILEGES','ROLE_INTERFACES','APPLICATION_INTERFACES','APPLICATION_MODULES','APPLICATIONS','FOUNDATION']::text[] as c),
expansion as (
  select array_agg(regexp_replace(x, '[''"\s]', '', 'g')) as c
  from unnest(string_to_array(coalesce((regexp_match(pg_get_functiondef('admin.fn_effective_interface_privileges(uuid,bigint)'::regprocedure), 'cp\.privilege_code\s+in\s*\(([^)]*)\)\s*where\s+p\.privilege_code\s*=\s*''FULL_ACCESS''', 'i'))[1], (regexp_match(pg_get_functiondef('admin.fn_effective_interface_privileges(uuid,bigint)'::regprocedure), 'cp\.privilege_code\s+in\s*\(([^)]*)\)', 'i'))[1]), ',')) x),
priv as (select p.privilege_id, p.privilege_code from admin.privilege p, expansion e where p.status and (p.privilege_code = 'FULL_ACCESS' or p.privilege_code <> all (e.c))),
protected as (
  select r.role_id, r.role_code, r.application_id, (r.role_code = 'ORG_ADMIN') as is_org_admin
  from admin.role r, excl_roles er
  where r.organization_id is null and r.status and r.application_id is not null
    and (r.role_code = 'ORG_ADMIN' or exists (select 1 from admin.application a where a.status and a.application_id = r.application_id and a.default_admin_role_code = r.role_code and r.role_code <> all (er.c)))),
covered as (
  select pr.role_id, ai.interface_id, ai.interface_code from protected pr join admin.application_interface ai on ai.application_id = pr.application_id and ai.status, excl_if ei
  where not (pr.is_org_admin and ai.interface_code = any (ei.c))),
target as (select c.role_id, c.interface_id, c.interface_code, p.privilege_id, p.privilege_code from covered c cross join priv p),
missing as (
  select t.* from target t where not exists (select 1 from admin.role_interface_privilege x where x.role_id = t.role_id and x.interface_id = t.interface_id and x.privilege_id = t.privilege_id and x.effect = 'ALLOW' and x.status))
select 'A. rows file 24 would add' as section, r.role_code as role, count(*)::text as value from missing m join admin.role r using (role_id) group by r.role_code
union all
select 'B. target rows per role', r.role_code, count(*)::text from target t join admin.role r using (role_id) group by r.role_code
union all
select 'C. screens gaining ' || m.privilege_code, r.role_code, count(distinct m.interface_id)::text from missing m join admin.role r using (role_id) group by m.privilege_code, r.role_code
union all
select 'D. protected roles', string_agg(role_code, ', ' order by role_code), count(*)::text from protected
union all
select 'E. ORG_ADMIN screens excluded (present and active)', string_agg(interface_code, ', ' order by interface_code), count(*)::text
  from admin.application_interface ai, excl_if ei, protected pr where pr.is_org_admin and ai.application_id = pr.application_id and ai.status and ai.interface_code = any (ei.c)
order by 1, 2;
