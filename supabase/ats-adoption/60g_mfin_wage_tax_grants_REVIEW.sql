-- REVIEW FILE (no ledger row; NOT a migration). PROPOSAL. Addendum item 5: who may use the wage-tax rules on MFIN "Taxes and statutory" (MFIN_PAYROLL_STATUTORY).
-- Needs file 60 applied. MFIN_ADMIN edits and approves; HRADMIN reads. One labelled section remains.
--   SECTION A  MFIN_ADMIN  READ, CREATE, UPDATE and APPROVE on MFIN_PAYROLL_STATUTORY. The live role already holds FULL_ACCESS there (and PUBLISH, DOWNLOAD, IMPORT, EXPORT); the explicit rows make the four privileges the functions
--                          check unmistakable instead of relying on FULL_ACCESS being read as "all".
--   (Old Section B, HRADMIN READ on MFIN_PAYROLL_STATUTORY, was removed 11 Nov 2026: the grant validator refuses HRADMIN on that MFIN interface. The Workforce panel works through READ on WFO_HR_EMP_TAX.)
-- AFTER IT RAN: in the app, as an administrator, open Access Control -> Role Permissions -> MFIN Admin and Save the grants unchanged, so admin.fn_sync_role_holders materializes the rows.
-- Workforce computes nothing: the Tax profile section only shows what mfin.fn_state_tax_estimate returns.
begin;

do $preflight$
declare v_priv text;
begin
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_PAYROLL_STATUTORY' and status) then
    raise exception 'WTR_GRANTS_DRIFT: interface MFIN_PAYROLL_STATUTORY is missing or inactive. Nothing was changed.';
  end if;
  if to_regclass('mfin.wage_tax_rule') is null then
    raise exception 'WTR_GRANTS_DRIFT: file 60 is not applied. Nothing was changed.';
  end if;
  foreach v_priv in array array['READ', 'CREATE', 'UPDATE', 'APPROVE'] loop
    if not exists (select 1 from admin.privilege where privilege_code = v_priv and status) then
      raise exception 'WTR_GRANTS_DRIFT: privilege % is missing or inactive. Nothing was changed.', v_priv;
    end if;
  end loop;
  if (select count(*) from admin.role where role_code = 'MFIN_ADMIN' and status) <> 1 then
    raise exception 'WTR_GRANTS_DRIFT: role MFIN_ADMIN is missing, inactive or ambiguous. Nothing was changed.';
  end if;
end $preflight$;

-- ===== BEGIN SECTION A: MFIN_ADMIN =====
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r join admin.application_interface ai on ai.interface_code = 'MFIN_PAYROLL_STATUTORY' and ai.status
join admin.privilege p on p.privilege_code in ('READ', 'CREATE', 'UPDATE', 'APPROVE') and p.status
where r.role_code = 'MFIN_ADMIN' and r.status
  and not exists (select 1 from admin.role_interface_privilege x where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);
-- ===== END SECTION A =====

commit;
