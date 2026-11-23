-- Rollback for 20261019090000_register_mfin_bank_interfaces.sql
begin;

delete from admin.role_interface_privilege
where interface_id in (
  select interface_id from admin.application_interface
  where interface_code in ('MFIN_ADM_BANK_ACCOUNT', 'MFIN_ACC_BANK_STATEMENT')
);

delete from admin.application_interface
where interface_code in ('MFIN_ADM_BANK_ACCOUNT', 'MFIN_ACC_BANK_STATEMENT');

commit;
