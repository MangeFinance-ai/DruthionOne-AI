-- REVIEW FILE (no ledger row; NOT a migration: grants are not changed in migrations, as in file 30). Payroll program, file 56g: who may use the employee profile tabs.
-- Needs file 56 applied (the seven new interface rows exist). The owner's rule of 2 Nov 2026, as restated 11 Nov: organization admins and WFO admins edit everything (they receive the new rows automatically, files 24 and 26);
-- HR admin READS compensation and edits bank, tax, leave and enrollments; HR manager READS compensation only; an employee READS their own, masked. Three labelled sections remain (A, B, D); delete any whole section (from its BEGIN comment
-- to its END comment) to drop it.
--
--   SECTION A  HRADMIN    READ on WFO_HR_COMPENSATION (the dashboard); READ, CREATE and UPDATE on WFO_HR_EMP_LEAVE and WFO_HR_EMP_BENEFITS (the two new tabs).
--                         (WFO_HR_EMP_BANK and WFO_HR_EMP_TAX, which gate the bank and tax tabs and their writes, are already granted to HRADMIN by file 30 and are not touched here.)
--   SECTION B  HRMANAGER  READ on WFO_HR_COMPENSATION and WFO_HR_EMP_COMPENSATION (the Compensation tab, view only). No bank, tax, leave or enrollment tab.
--   SECTION D  EMPLOYEE   READ on WFO_MY_COMP, WFO_MY_LEAVE_BAL, WFO_MY_BANK, WFO_MY_TAX and WFO_MY_BENEFITS for every role that already holds READ on WFO_MY_PROFILE (the same additive rule as the My Profile tabs in P1).
--                         READ ONLY: nothing is copied from the UPDATE, CREATE or DELETE a role may hold on WFO_MY_PROFILE or any other My Profile tab. The VERIFY file asserts that no role holds more than READ on the five.
--
-- AS RUN IN PRODUCTION (11 Nov 2026): Sections C and E were removed. HRADMIN already holds FULL_ACCESS on WFO_CFG_LEAVE_TYPE and on WFO_HR_EMP_COMPENSATION, so no leave-configuration grant is needed (old Section E) and pay writes stay with HR admin (old Section C, owner item 16).
-- Section D carries the extra condition fn_is_valid_role_interface, so a role the grant validator refuses is skipped instead of failing the whole file.
-- Whoever holds these may still never change their OWN pay, bank or tax profile (files 27 and 54 enforce that in the database).
--
-- AFTER IT RAN (in the app, as an administrator; not a SQL Editor call, because admin.fn_sync_role_holders needs auth.uid()): open Access Control -> Role Permissions -> HR Admin, HR Manager and Employee, and Save each
-- role's grants unchanged. That calls admin.fn_save_role_grants, which calls admin.fn_sync_role_holders and materializes the new per-screen rows for the people already holding the role. Do not edit admin.user_role by hand.
-- Then run 56_wfo_benefits_interfaces_VERIFY.sql.

begin;

do $preflight$
declare v_role text; v_code text; v_priv text;
begin
  foreach v_code in array array['WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS', 'WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION', 'WFO_CFG_LEAVE_TYPE', 'WFO_MY_PROFILE'] loop
    if not exists (select 1 from admin.application_interface where interface_code = v_code and status = true) then
      raise exception 'BENEFITS_GRANTS_DRIFT: interface % is missing or inactive (apply file 56 first). Nothing was changed.', v_code;
    end if;
  end loop;
  foreach v_priv in array array['READ', 'CREATE', 'UPDATE'] loop
    if not exists (select 1 from admin.privilege where privilege_code = v_priv and status = true) then
      raise exception 'BENEFITS_GRANTS_DRIFT: privilege % is missing or inactive. Nothing was changed.', v_priv;
    end if;
  end loop;
  foreach v_role in array array['HRADMIN', 'HRMANAGER'] loop
    if (select count(*) from admin.role where role_code = v_role and status = true) <> 1 then
      raise exception 'BENEFITS_GRANTS_DRIFT: role % is missing, inactive or ambiguous. Nothing was changed.', v_role;
    end if;
    foreach v_code in array array['WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_HR_EMP_COMPENSATION', 'WFO_HR_COMPENSATION', 'WFO_CFG_LEAVE_TYPE'] loop
      if not admin.fn_is_valid_role_interface((select role_id from admin.role where role_code = v_role and status = true), (select interface_id from admin.application_interface where interface_code = v_code)) then
        raise exception 'BENEFITS_GRANTS_DRIFT: the grant validator would refuse % on %. Nothing was changed.', v_code, v_role;
      end if;
    end loop;
  end loop;
end $preflight$;

-- ===== BEGIN SECTION A: HRADMIN =====
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from (values ('WFO_HR_COMPENSATION', 'READ'),
             ('WFO_HR_EMP_LEAVE', 'READ'), ('WFO_HR_EMP_LEAVE', 'CREATE'), ('WFO_HR_EMP_LEAVE', 'UPDATE'),
             ('WFO_HR_EMP_BENEFITS', 'READ'), ('WFO_HR_EMP_BENEFITS', 'CREATE'), ('WFO_HR_EMP_BENEFITS', 'UPDATE')) w (interface_code, privilege_code)
join admin.role r on r.role_code = 'HRADMIN' and r.status = true
join admin.application_interface ai on ai.interface_code = w.interface_code and ai.status = true
join admin.privilege p on p.privilege_code = w.privilege_code and p.status = true
where not exists (select 1 from admin.role_interface_privilege x where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);
-- ===== END SECTION A =====

-- ===== BEGIN SECTION B: HRMANAGER (compensation only, view only) =====
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from (values ('WFO_HR_EMP_COMPENSATION'), ('WFO_HR_COMPENSATION')) w (interface_code)
join admin.role r on r.role_code = 'HRMANAGER' and r.status = true
join admin.application_interface ai on ai.interface_code = w.interface_code and ai.status = true
join admin.privilege p on p.privilege_code = 'READ' and p.status = true
where not exists (select 1 from admin.role_interface_privilege x where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);
-- ===== END SECTION B =====

-- ===== BEGIN SECTION D: EMPLOYEE (five My Profile tabs, READ only) =====
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select distinct rip.role_id, tab.interface_id, p.privilege_id, 'ALLOW', true
from admin.role_interface_privilege rip
join admin.application_interface owner_iface on owner_iface.interface_id = rip.interface_id and owner_iface.interface_code = 'WFO_MY_PROFILE'
join admin.privilege p on p.privilege_id = rip.privilege_id and p.privilege_code = 'READ'
join admin.application_interface tab on tab.interface_code in ('WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS')
where rip.status and rip.effect = 'ALLOW' and admin.fn_is_valid_role_interface(rip.role_id, tab.interface_id)
  and not exists (select 1 from admin.role_interface_privilege x where x.role_id = rip.role_id and x.interface_id = tab.interface_id and x.privilege_id = p.privilege_id);
-- ===== END SECTION D =====

-- Review before COMMIT. The owner may ROLLBACK instead.
select r.role_code, ai.interface_code, string_agg(p.privilege_code, ', ' order by p.privilege_code) as privileges
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code in ('WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS', 'WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION', 'WFO_CFG_LEAVE_TYPE')
join admin.privilege p on p.privilege_id = rip.privilege_id
where rip.status and rip.effect = 'ALLOW' and r.role_code in ('HRADMIN', 'HRMANAGER', 'EMPLOYEE', 'WFO_ADMIN')
group by r.role_code, ai.interface_code order by 1, 2;

commit;
