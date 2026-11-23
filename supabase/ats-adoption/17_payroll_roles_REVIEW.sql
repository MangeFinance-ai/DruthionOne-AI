-- ✅ APPLIED TO PRODUCTION 30 Oct 2026 (via the Supabase tool, with the owner's explicit yes) IN THIS TRIMMED FORM. Kept as the record of exactly what ran.
-- REVIEW FILE (no ledger row). Payroll build, file 17: the payroll role and its grants.
-- Supersedes 14_payroll_admin_role_grants_REVIEW.sql, which must never run.
--
-- WHAT RAN: PAYROLL_ADMIN only.
--   (a) role PAYROLL_ADMIN ('Payroll Admin'): global (organization_id NULL), application_id = MFIN (4), status true, like the ORG_ADMIN template
--       (20260929100000_org_admin_global_template.sql); plus an active role_application for MFIN so the role can be assigned
--       (HRADMIN has none and cannot be).
--   (b) eight explicit ALLOW grants on MFIN_MONTHLY_PAYROLL: CREATE, READ, UPDATE, DELETE, APPROVE, PUBLISH, DOWNLOAD, EXPORT. Never FULL_ACCESS
--       (it implies none of PUBLISH, DOWNLOAD or EXPORT). No other role is granted anything. WFO_MY_PAYSLIPS grants are untouched.
--
-- WHY ORG_ADMIN IS NOT IN IT: the first version also granted the same eight to ORG_ADMIN. The live trigger
-- trg_validate_role_interface_privilege (admin.fn_validate_role_interface_privilege -> admin.fn_is_valid_role_interface, migration
-- 20260930353000) only lets a role hold screens of its OWN application. ORG_ADMIN has application_id 2 (ROOT) and MFIN_MONTHLY_PAYROLL belongs to
-- application 4, so it refused ("Interface 153 cannot be granted to role 13") and the transaction rolled back. Nobody but PAYROLL_ADMIN holds payroll.
-- ORG_ADMIN people who need payroll are assigned PAYROLL_ADMIN (they can assign it to themselves). There is no "re-save ORG_ADMIN" step.
--
-- AFTER IT RAN (in the app, as an administrator; none of these is a SQL Editor call, because admin.fn_sync_role_holders needs auth.uid()):
--  1. Enable PAYROLL_ADMIN for organization 181: Access Control -> Roles -> Payroll Admin -> Organizations -> enable DTS PVT LTD
--     (the panel calls admin.fn_enable_role_for_organization).
--  2. Assign PAYROLL_ADMIN to the payroll users, and to the ORG_ADMIN people who need payroll (they assign it to themselves).
--  3. Have each of them sign in once so their per-interface rows exist, then check the Payroll menu.
--  If an assigned holder does not see Payroll, open Access Control -> Role Permissions -> Payroll Admin and Save the grants (this calls
--  admin.fn_save_role_grants, which calls admin.fn_sync_role_holders in one transaction); do not edit user_role rows by hand.
-- Verified live after it ran: 8 grant rows (APPROVE, CREATE, DELETE, DOWNLOAD, EXPORT, PUBLISH, READ, UPDATE), role application 4, 0 holders,
-- 0 organizations enabled, 0 MFIN grants on ORG_ADMIN.

begin;

do $preflight$
declare
  v_code text;
begin
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL' and status = true) then
    raise exception 'PAYROLL_ROLES_DRIFT: MFIN_MONTHLY_PAYROLL is missing; apply files 12 and 13 first.';
  end if;
  foreach v_code in array array['CREATE','READ','UPDATE','DELETE','APPROVE','PUBLISH','DOWNLOAD','EXPORT'] loop
    if not exists (select 1 from admin.privilege where privilege_code = v_code and status = true) then
      raise exception 'PAYROLL_ROLES_DRIFT: privilege % is missing or inactive (EXPORT comes from file 16).', v_code;
    end if;
  end loop;
  if exists (select 1 from admin.role where role_code = 'PAYROLL_ADMIN') then
    raise exception 'PAYROLL_ROLES_DRIFT: PAYROLL_ADMIN already exists.';
  end if;
  if exists (
    select 1 from admin.role_interface_privilege rip
    join admin.application_interface ai on ai.interface_id = rip.interface_id
    where ai.interface_code = 'MFIN_MONTHLY_PAYROLL' and rip.status = true
  ) then
    raise exception 'PAYROLL_ROLES_DRIFT: some role already holds a privilege on MFIN_MONTHLY_PAYROLL.';
  end if;
end $preflight$;

insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
select 'PAYROLL_ADMIN', 'Payroll Admin',
       'Runs payroll: generate, edit, approve, publish, download and export. Reusable template (organization_id NULL); an organization opts in through admin.organization_role. Approval must be by someone other than whoever generated the run.',
       null, a.application_id, true
from admin.application a where a.application_code = 'MFIN';

insert into admin.role_application (role_id, application_id, status)
select r.role_id, a.application_id, true
from admin.role r cross join admin.application a
where r.role_code = 'PAYROLL_ADMIN' and a.application_code = 'MFIN'
  and not exists (select 1 from admin.role_application ra where ra.role_id = r.role_id and ra.application_id = a.application_id);

insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'MFIN_MONTHLY_PAYROLL' and ai.status = true
join admin.privilege p on p.privilege_code in ('CREATE','READ','UPDATE','DELETE','APPROVE','PUBLISH','DOWNLOAD','EXPORT') and p.status = true
where r.role_code = 'PAYROLL_ADMIN' and r.status = true
  and not exists (
    select 1 from admin.role_interface_privilege x
    where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);

do $postcheck$
begin
  if (select count(*) from admin.role_interface_privilege rip
      join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_MONTHLY_PAYROLL'
      where rip.status = true and rip.effect = 'ALLOW') <> 8
     or exists (select 1 from admin.role_interface_privilege rip
                join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_MONTHLY_PAYROLL'
                join admin.role r on r.role_id = rip.role_id
                where rip.status = true and r.role_code <> 'PAYROLL_ADMIN') then
    raise exception 'PAYROLL_ROLES_DRIFT: postcheck failed, expected exactly 8 grant rows, all on PAYROLL_ADMIN.';
  end if;
end $postcheck$;

-- Review before COMMIT: exactly one role, eight privileges.
select r.role_code, string_agg(p.privilege_code, ', ' order by p.privilege_code) as privileges, count(*) as n
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_MONTHLY_PAYROLL'
join admin.privilege p on p.privilege_id = rip.privilege_id
where rip.status = true
group by r.role_code order by r.role_code;

notify pgrst, 'reload schema';

commit;
