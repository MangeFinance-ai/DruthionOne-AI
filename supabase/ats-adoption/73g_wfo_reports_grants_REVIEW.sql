-- REVIEW FILE (no ledger row; NOT a migration: grants are not changed in migrations, as in file 30). Reports program, file 73g: who may open the seven workforce reports and the dashboard sections behind them.
-- Needs file 73 applied (the six new WFO_RPT_* interface rows exist; WFO_RPT_HEADCOUNT already existed) and the report functions (files 74 to 81).
-- OWNER'S DECISION (12 Nov 2026): organization admins and WFO admins see everything (they receive the new rows automatically, files 24 and 26, including EXPORT);
-- HR admin reads AND exports all seven reports, INCLUDING Compensation and Diversity; HR manager reads Headcount and Attendance for their own direct reports only (the report functions return TEAM scope
-- to anyone who does not hold READ on WFO_HR_EMPLOYEE or an organization admin role); an employee gets no report. Two labelled sections (A, B); delete a whole section (from its BEGIN comment to its END comment) to drop it.
--
--   SECTION A  HRADMIN    READ and EXPORT on WFO_RPT_HEADCOUNT, _ATTRITION, _ATTENDANCE, _COMPENSATION, _RECRUITMENT, _DIVERSITY, _COMPLIANCE.
--                         To keep pay or demographics with the organization admin only, delete the WFO_RPT_COMPENSATION and WFO_RPT_DIVERSITY lines from this section.
--   SECTION B  HRMANAGER  READ on WFO_RPT_HEADCOUNT and WFO_RPT_ATTENDANCE. No EXPORT.
--
-- AFTER IT RAN (in the app, as an administrator; not a SQL Editor call, because admin.fn_sync_role_holders needs auth.uid()): open Access Control -> Role Permissions -> HR Admin and HR Manager, and Save each
-- role's grants unchanged. That calls admin.fn_save_role_grants, which calls admin.fn_sync_role_holders and materializes the new per-screen rows for the people already holding the role. Do not edit admin.user_role by hand.
-- Then run 73_wfo_reports_foundation_VERIFY.sql.

begin;

do $preflight$
declare v_role text; v_code text; v_priv text;
begin
  foreach v_code in array array['WFO_RPT_HEADCOUNT', 'WFO_RPT_ATTRITION', 'WFO_RPT_ATTENDANCE', 'WFO_RPT_COMPENSATION', 'WFO_RPT_RECRUITMENT', 'WFO_RPT_DIVERSITY', 'WFO_RPT_COMPLIANCE'] loop
    if not exists (select 1 from admin.application_interface where interface_code = v_code and status = true) then
      raise exception 'REPORTS_GRANTS_DRIFT: interface % is missing or inactive (apply file 73 first). Nothing was changed.', v_code;
    end if;
  end loop;
  foreach v_priv in array array['READ', 'EXPORT'] loop
    if not exists (select 1 from admin.privilege where privilege_code = v_priv and status = true) then
      raise exception 'REPORTS_GRANTS_DRIFT: privilege % is missing or inactive. Nothing was changed.', v_priv;
    end if;
  end loop;
  foreach v_role in array array['HRADMIN', 'HRMANAGER'] loop
    if (select count(*) from admin.role where role_code = v_role and status = true) <> 1 then
      raise exception 'REPORTS_GRANTS_DRIFT: role % is missing, inactive or ambiguous. Nothing was changed.', v_role;
    end if;
    foreach v_code in array array['WFO_RPT_HEADCOUNT', 'WFO_RPT_ATTENDANCE'] loop
      if not admin.fn_is_valid_role_interface((select role_id from admin.role where role_code = v_role and status = true), (select interface_id from admin.application_interface where interface_code = v_code)) then
        raise exception 'REPORTS_GRANTS_DRIFT: the grant validator would refuse % on %. Nothing was changed.', v_code, v_role;
      end if;
    end loop;
  end loop;
end $preflight$;

-- ===== BEGIN SECTION A: HRADMIN =====
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from (values ('WFO_RPT_HEADCOUNT'), ('WFO_RPT_ATTRITION'), ('WFO_RPT_ATTENDANCE'), ('WFO_RPT_COMPENSATION'), ('WFO_RPT_RECRUITMENT'), ('WFO_RPT_DIVERSITY'), ('WFO_RPT_COMPLIANCE')) i (interface_code)
cross join (values ('READ'), ('EXPORT')) w (privilege_code)
join admin.role r on r.role_code = 'HRADMIN' and r.status = true
join admin.application_interface ai on ai.interface_code = i.interface_code and ai.status = true
join admin.privilege p on p.privilege_code = w.privilege_code and p.status = true
where admin.fn_is_valid_role_interface(r.role_id, ai.interface_id)
  and not exists (select 1 from admin.role_interface_privilege x where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);
-- ===== END SECTION A =====

-- ===== BEGIN SECTION B: HRMANAGER (their own direct reports only; no export) =====
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from (values ('WFO_RPT_HEADCOUNT', 'READ'), ('WFO_RPT_ATTENDANCE', 'READ')) w (interface_code, privilege_code)
join admin.role r on r.role_code = 'HRMANAGER' and r.status = true
join admin.application_interface ai on ai.interface_code = w.interface_code and ai.status = true
join admin.privilege p on p.privilege_code = w.privilege_code and p.status = true
where admin.fn_is_valid_role_interface(r.role_id, ai.interface_id)
  and not exists (select 1 from admin.role_interface_privilege x where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);
-- ===== END SECTION B =====

do $postcheck$
begin
  if exists (select 1 from admin.role_interface_privilege x join admin.role r on r.role_id = x.role_id and r.role_code = 'HRMANAGER'
             join admin.application_interface ai on ai.interface_id = x.interface_id and ai.interface_code like 'WFO_RPT\_%'
             join admin.privilege p on p.privilege_id = x.privilege_id and p.privilege_code <> 'READ' where x.effect = 'ALLOW' and x.status) then
    raise exception 'REPORTS_GRANTS_POSTCHECK: HRMANAGER holds more than READ on a report. Rolling back.';
  end if;
end $postcheck$;

commit;
