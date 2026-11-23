-- REVIEW FILE (no ledger row; NOT a migration: WFO-RULES forbid changing grants in migrations). Payroll build, file 30: who may use People > Compensation besides the organization admins.
-- Needs file 29 applied (the three interface rows exist). Owner decision of 2 Nov 2026. Two labelled sections; delete either whole section (from its BEGIN comment to its END comment) to drop it.
--
--   SECTION A  HRADMIN   READ on WFO_HR_COMPENSATION; READ, CREATE and UPDATE on WFO_HR_EMP_BANK and WFO_HR_EMP_TAX.
--                        (It already holds FULL_ACCESS on WFO_HR_EMP_COMPENSATION, interface 133, and that is unchanged: HR admins may change pay.)
--   SECTION B  HRMANAGER READ on WFO_HR_COMPENSATION, WFO_HR_EMP_COMPENSATION, WFO_HR_EMP_BANK and WFO_HR_EMP_TAX. View only: no CREATE, no UPDATE anywhere.
-- Nothing for anyone else: organization admins and WFO admins get the three screens automatically (files 24 and 26); PAYROLL_ADMIN cannot hold Workforce screens (fn_is_valid_role_interface).
-- Whoever holds these may still never change their OWN pay, bank account or tax profile (file 27 enforces that in the database).
--
-- AFTER IT RAN (in the app, as an administrator; not a SQL Editor call, because admin.fn_sync_role_holders needs auth.uid()): open Access Control -> Role Permissions -> HR Admin, then HR Manager,
-- and Save each role's grants unchanged. That calls admin.fn_save_role_grants, which calls admin.fn_sync_role_holders and materializes the new per-screen rows for the people already holding the role.
-- Do not edit admin.user_role by hand. Then run 30_payroll_compensation_grants_VERIFY.sql.

begin;

do $preflight$
declare
  v_role text;
  v_code text;
  v_priv text;
begin
  foreach v_code in array array['WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX'] loop
    if not exists (select 1 from admin.application_interface where interface_code = v_code and status = true) then
      raise exception 'COMPENSATION_GRANTS_DRIFT: interface % is missing or inactive (apply file 29 first). Nothing was changed.', v_code;
    end if;
  end loop;
  foreach v_priv in array array['READ', 'CREATE', 'UPDATE'] loop
    if not exists (select 1 from admin.privilege where privilege_code = v_priv and status = true) then
      raise exception 'COMPENSATION_GRANTS_DRIFT: privilege % is missing or inactive. Nothing was changed.', v_priv;
    end if;
  end loop;
  foreach v_role in array array['HRADMIN', 'HRMANAGER'] loop
    if (select count(*) from admin.role where role_code = v_role and status = true) <> 1 then
      raise exception 'COMPENSATION_GRANTS_DRIFT: role % is missing, inactive or ambiguous. Nothing was changed.', v_role;
    end if;
    -- the live grant validator: a role may hold only screens of its own application
    foreach v_code in array array['WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX'] loop
      if not admin.fn_is_valid_role_interface((select role_id from admin.role where role_code = v_role and status = true), (select interface_id from admin.application_interface where interface_code = v_code)) then
        raise exception 'COMPENSATION_GRANTS_DRIFT: the grant validator would refuse % on %. Nothing was changed.', v_code, v_role;
      end if;
    end loop;
  end loop;
end $preflight$;

-- ===== BEGIN SECTION A: HRADMIN =====
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from (values ('WFO_HR_COMPENSATION', 'READ'),
             ('WFO_HR_EMP_BANK', 'READ'), ('WFO_HR_EMP_BANK', 'CREATE'), ('WFO_HR_EMP_BANK', 'UPDATE'),
             ('WFO_HR_EMP_TAX', 'READ'), ('WFO_HR_EMP_TAX', 'CREATE'), ('WFO_HR_EMP_TAX', 'UPDATE')) w(interface_code, privilege_code)
join admin.role r on r.role_code = 'HRADMIN' and r.status = true
join admin.application_interface ai on ai.interface_code = w.interface_code and ai.status = true
join admin.privilege p on p.privilege_code = w.privilege_code and p.status = true
where not exists (select 1 from admin.role_interface_privilege x where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);
-- ===== END SECTION A =====

-- ===== BEGIN SECTION B: HRMANAGER (view only) =====
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from (values ('WFO_HR_COMPENSATION'), ('WFO_HR_EMP_COMPENSATION'), ('WFO_HR_EMP_BANK'), ('WFO_HR_EMP_TAX')) w(interface_code)
join admin.role r on r.role_code = 'HRMANAGER' and r.status = true
join admin.application_interface ai on ai.interface_code = w.interface_code and ai.status = true
join admin.privilege p on p.privilege_code = 'READ' and p.status = true
where not exists (select 1 from admin.role_interface_privilege x where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);
-- ===== END SECTION B =====

-- Review before COMMIT. The owner may ROLLBACK instead.
select r.role_code, ai.interface_code, string_agg(p.privilege_code, ', ' order by p.privilege_code) as privileges
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id and r.role_code in ('HRADMIN', 'HRMANAGER')
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX')
join admin.privilege p on p.privilege_id = rip.privilege_id
where rip.status and rip.effect = 'ALLOW'
group by r.role_code, ai.interface_code order by 1, 2;

commit;
