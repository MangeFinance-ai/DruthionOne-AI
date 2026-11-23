-- READ-ONLY. C16_DRIFT #21: grants that exist although trg_validate_role_interface_privilege would refuse them today
-- (the ADMIN role's MFIN grants). Selects only; nothing is changed. Run each query separately in the SQL Editor.
--
-- "Refused today" below means what production's validator checks (C16_DRIFT #21): an ACTIVE ALLOW grant for which
-- admin.fn_is_valid_role_interface(role_id, interface_id) is false — asked directly, so it is production's own rule.

-- 1. The validator itself: function body, md5, and its trigger (send this: the test harness carries a reconstruction).
select p.oid::regprocedure as fn, md5(p.prosrc) as md5, p.prosecdef as security_definer, pg_get_functiondef(p.oid) as definition,
       (select string_agg(pg_get_triggerdef(t.oid), E'\n') from pg_trigger t where t.tgfoid = p.oid and not t.tgisinternal) as triggers
from pg_proc p where p.oid = to_regprocedure('admin.fn_validate_role_interface_privilege()');

-- 2. Summary: per role and application, grants the validator would refuse today, and whether anyone can USE them —
--    an active user_role row for that role on that interface (fn_effective_interface_privileges reads grants through
--    user_role), and how many distinct users / organizations that is.
with g as (
  select rip.*, ro.role_code::text as role_code, ra_role.application_code::text as role_application_code, ai.interface_code::text as interface_code,
         a.application_code::text as interface_application, pr.privilege_code::text as privilege_code,
         (rip.status and rip.effect = 'ALLOW' and not admin.fn_is_valid_role_interface(rip.role_id, rip.interface_id)) as refused_today
  from admin.role_interface_privilege rip
  join admin.role ro on ro.role_id = rip.role_id
  left join admin.application ra_role on ra_role.application_id = ro.application_id
  join admin.application_interface ai on ai.interface_id = rip.interface_id
  join admin.application a on a.application_id = ai.application_id
  join admin.privilege pr on pr.privilege_id = rip.privilege_id
)
select g.role_id, g.role_code, g.role_application_code as role_belongs_to,
       (select string_agg(ap.application_code::text, ', ' order by ap.application_code) from admin.role_application ra
        join admin.application ap on ap.application_id = ra.application_id where ra.role_id = g.role_id and ra.status) as role_applications,
       g.interface_application, count(*) as grants, count(distinct g.interface_id) as interfaces,
       count(*) filter (where g.status) as active_grants,
       string_agg(distinct g.privilege_code, ', ') as privileges,
       (select count(*) from admin.user_role ur where ur.role_id = g.role_id and ur.status
          and ur.interface_id in (select g2.interface_id from g g2 where g2.role_id = g.role_id and g2.refused_today)) as active_assignments_using_them,
       (select count(distinct ur.auth_user_id) from admin.user_role ur where ur.role_id = g.role_id and ur.status
          and ur.interface_id in (select g2.interface_id from g g2 where g2.role_id = g.role_id and g2.refused_today)) as users,
       (select count(distinct ur.organization_id) from admin.user_role ur where ur.role_id = g.role_id and ur.status
          and ur.interface_id in (select g2.interface_id from g g2 where g2.role_id = g.role_id and g2.refused_today)) as organizations
from g where g.refused_today
group by g.role_id, g.role_code, g.role_application_code, g.interface_application
order by g.role_id, g.interface_application;

-- 3. Detail: one row per refused-today grant — role, interface, privilege, and who holds an active assignment using it.
select ro.role_id, ro.role_code::text as role_code, ai.interface_id, ai.interface_code::text as interface_code, ai.interface_name,
       a.application_code::text as interface_application, pr.privilege_code::text as privilege_code, rip.effect, rip.status as grant_active,
       (select count(*) from admin.user_role ur where ur.role_id = rip.role_id and ur.interface_id = rip.interface_id and ur.status) as active_assignments,
       (select string_agg(distinct ur.organization_id::text, ', ') from admin.user_role ur
        where ur.role_id = rip.role_id and ur.interface_id = rip.interface_id and ur.status) as in_organizations
from admin.role_interface_privilege rip
join admin.role ro on ro.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id
join admin.application a on a.application_id = ai.application_id
join admin.privilege pr on pr.privilege_id = rip.privilege_id
where rip.status and rip.effect = 'ALLOW' and not admin.fn_is_valid_role_interface(rip.role_id, rip.interface_id)
order by ro.role_id, ai.interface_code, pr.privilege_code;
