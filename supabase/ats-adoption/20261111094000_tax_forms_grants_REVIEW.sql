-- REVIEW FILE (no ledger row; NOT a migration: grants are never changed in migrations). Tax forms: who may use the two new pages besides the admins.
-- Needs 20261111094000_tax_forms_navigation applied (the two menu rows exist). Two labelled sections; delete either whole section (from its BEGIN comment to
-- its END comment) to drop it. Design decision 3, default taken on 11 Nov 2026: approving and issuing are separate privileges, and employees get only My tax forms.
--
--   SECTION A  EMPLOYEE       READ, UPDATE and DOWNLOAD on WFO_MY_TAX_FORMS: see own issued forms, fill and submit own declaration, attach proofs, download own files.
--   SECTION B  PAYROLL_ADMIN  READ, CREATE, APPROVE, PUBLISH and DOWNLOAD on MFIN_TAX_FORMS: see the list, upload, approve or return declarations, issue and withdraw, download.
-- Nothing for anyone else: MFIN_ADMIN and WFO_ADMIN get their page by the insert trigger (files 24 and 26), which is how organization admins reach both.
-- A manager role gets nothing: a manager never sees a team member's tax forms. Payroll can never edit a declaration or decide its own (the functions enforce both).
--
-- AFTER IT RAN (in the app, as an administrator; not a SQL Editor call, because admin.fn_sync_role_holders needs auth.uid()): open Access Control -> Role Permissions -> Employee,
-- then Payroll Admin, and Save each role's grants unchanged. That materializes the new per-screen rows for the people already holding the role. Do not edit admin.user_role by hand.
-- Then run 20261111094000_tax_forms_navigation_VERIFY.sql again: EMPLOYEE and PAYROLL_ADMIN now appear in the roles column.

begin;

do $preflight$
declare
  v_role text;
  v_code text;
  v_priv text;
begin
  foreach v_code in array array['MFIN_TAX_FORMS', 'WFO_MY_TAX_FORMS'] loop
    if not exists (select 1 from admin.application_interface where interface_code = v_code and status = true) then
      raise exception 'TAX_FORMS_GRANTS_DRIFT: interface % is missing or inactive (apply 20261111094000_tax_forms_navigation first). Nothing was changed.', v_code;
    end if;
  end loop;
  foreach v_priv in array array['READ', 'CREATE', 'UPDATE', 'APPROVE', 'PUBLISH', 'DOWNLOAD'] loop
    if not exists (select 1 from admin.privilege where privilege_code = v_priv and status = true) then
      raise exception 'TAX_FORMS_GRANTS_DRIFT: privilege % is missing or inactive. Nothing was changed.', v_priv;
    end if;
  end loop;
  foreach v_role in array array['EMPLOYEE', 'PAYROLL_ADMIN'] loop
    if (select count(*) from admin.role where role_code = v_role and status = true and organization_id is null) <> 1 then
      raise exception 'TAX_FORMS_GRANTS_DRIFT: role % is missing, inactive or ambiguous. Nothing was changed.', v_role;
    end if;
  end loop;
  -- the live grant validator: a role may hold only screens of its own application
  if not admin.fn_is_valid_role_interface((select role_id from admin.role where role_code = 'EMPLOYEE' and status and organization_id is null),
                                          (select interface_id from admin.application_interface where interface_code = 'WFO_MY_TAX_FORMS')) then
    raise exception 'TAX_FORMS_GRANTS_DRIFT: the grant validator would refuse WFO_MY_TAX_FORMS on EMPLOYEE. Nothing was changed.';
  end if;
  if not admin.fn_is_valid_role_interface((select role_id from admin.role where role_code = 'PAYROLL_ADMIN' and status and organization_id is null),
                                          (select interface_id from admin.application_interface where interface_code = 'MFIN_TAX_FORMS')) then
    raise exception 'TAX_FORMS_GRANTS_DRIFT: the grant validator would refuse MFIN_TAX_FORMS on PAYROLL_ADMIN. Nothing was changed.';
  end if;
end $preflight$;

-- ===== BEGIN SECTION A: EMPLOYEE =====
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from (values ('READ'), ('UPDATE'), ('DOWNLOAD')) w(privilege_code)
join admin.role r on r.role_code = 'EMPLOYEE' and r.status = true and r.organization_id is null
join admin.application_interface ai on ai.interface_code = 'WFO_MY_TAX_FORMS' and ai.status = true
join admin.privilege p on p.privilege_code = w.privilege_code and p.status = true
where not exists (select 1 from admin.role_interface_privilege x where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);
-- ===== END SECTION A =====

-- ===== BEGIN SECTION B: PAYROLL_ADMIN =====
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from (values ('READ'), ('CREATE'), ('APPROVE'), ('PUBLISH'), ('DOWNLOAD')) w(privilege_code)
join admin.role r on r.role_code = 'PAYROLL_ADMIN' and r.status = true and r.organization_id is null
join admin.application_interface ai on ai.interface_code = 'MFIN_TAX_FORMS' and ai.status = true
join admin.privilege p on p.privilege_code = w.privilege_code and p.status = true
where not exists (select 1 from admin.role_interface_privilege x where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);
-- ===== END SECTION B =====

-- Review before COMMIT. The owner may ROLLBACK instead.
select r.role_code, ai.interface_code, string_agg(p.privilege_code, ', ' order by p.privilege_code) as privileges
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code in ('MFIN_TAX_FORMS', 'WFO_MY_TAX_FORMS')
join admin.privilege p on p.privilege_id = rip.privilege_id
where rip.status and rip.effect = 'ALLOW'
group by r.role_code, ai.interface_code order by 2, 1;

commit;
