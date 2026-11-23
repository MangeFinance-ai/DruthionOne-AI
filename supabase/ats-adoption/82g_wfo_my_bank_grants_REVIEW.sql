-- REVIEW FILE (no ledger row; NOT a migration: grants are not changed in migrations, as in file 30). File 82g: who may add, change and remove their own bank account.
-- Needs file 82 applied. OWNER'S DECISION (12 Nov 2026): the EMPLOYEE role may add, change and remove its own bank account, no HR approval (CREATE, UPDATE and DELETE on WFO_MY_BANK). It keeps READ only on WFO_MY_COMP, WFO_MY_LEAVE_BAL, WFO_MY_TAX and WFO_MY_BENEFITS:
-- compensation, leave, tax profile and benefits stay read only for employees.
-- To drop this, do not run the file. To remove it, run 82g_wfo_my_bank_grants_REVIEW_rollback.sql.
--
-- AFTER IT RAN (in the app, as an administrator; not a SQL Editor call, because admin.fn_sync_role_holders needs auth.uid()): open Access Control -> Role Permissions -> Employee and Save the role's grants unchanged.
-- Do not edit admin.user_role by hand.

begin;

do $preflight$
begin
  if to_regprocedure('wfo.fn_wfo_save_my_bank_account(jsonb)') is null then
    raise exception 'MY_BANK_GRANTS_DRIFT: apply file 82 first. Nothing was changed.';
  end if;
  if (select count(*) from admin.role where role_code = 'EMPLOYEE' and status = true) <> 1 then
    raise exception 'MY_BANK_GRANTS_DRIFT: role EMPLOYEE is missing, inactive or ambiguous. Nothing was changed.';
  end if;
  if (select count(*) from admin.privilege where privilege_code in ('CREATE', 'UPDATE', 'DELETE') and status = true) <> 3 then
    raise exception 'MY_BANK_GRANTS_DRIFT: privilege CREATE, UPDATE or DELETE is missing or inactive. Nothing was changed.';
  end if;
  if not admin.fn_is_valid_role_interface((select role_id from admin.role where role_code = 'EMPLOYEE' and status = true), (select interface_id from admin.application_interface where interface_code = 'WFO_MY_BANK')) then
    raise exception 'MY_BANK_GRANTS_DRIFT: the grant validator would refuse WFO_MY_BANK on EMPLOYEE. Nothing was changed.';
  end if;
end $preflight$;

insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'WFO_MY_BANK' and ai.status = true
join admin.privilege p on p.privilege_code in ('CREATE', 'UPDATE', 'DELETE') and p.status = true
where r.role_code = 'EMPLOYEE' and r.status = true
  and not exists (select 1 from admin.role_interface_privilege x where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);

do $postcheck$
begin
  if exists (select 1 from admin.role_interface_privilege x join admin.role r on r.role_id = x.role_id and r.role_code = 'EMPLOYEE'
             join admin.application_interface ai on ai.interface_id = x.interface_id and ai.interface_code in ('WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_TAX', 'WFO_MY_BENEFITS')
             join admin.privilege p on p.privilege_id = x.privilege_id and p.privilege_code <> 'READ' where x.effect = 'ALLOW' and x.status) then
    raise exception 'MY_BANK_GRANTS_POSTCHECK: EMPLOYEE holds more than READ on compensation, leave, tax or benefits. Rolling back.';
  end if;
  if exists (select 1 from admin.role_interface_privilege x join admin.role r on r.role_id = x.role_id and r.role_code = 'EMPLOYEE'
             join admin.application_interface ai on ai.interface_id = x.interface_id and ai.interface_code = 'WFO_MY_BANK'
             join admin.privilege p on p.privilege_id = x.privilege_id and p.privilege_code not in ('READ', 'CREATE', 'UPDATE', 'DELETE') where x.effect = 'ALLOW' and x.status) then
    raise exception 'MY_BANK_GRANTS_POSTCHECK: EMPLOYEE holds more than READ, CREATE, UPDATE and DELETE on WFO_MY_BANK. Rolling back.';
  end if;
end $postcheck$;

commit;
