-- Rollback for 20261022130000_wfo_payslips_order_PROPOSED.sql.
begin;
do $preflight$
begin
  if not exists (select 1 from admin.application_interface where interface_id = 144
      and interface_code = 'WFO_MY_PAYSLIPS' and application_id = 5 and module_id = 19 and display_order = 50) then
    raise exception 'WFO_PAYSLIPS_ORDER_ROLLBACK_DRIFT: expected My Payslips at order 50';
  end if;
  if not exists (select 1 from admin.application_interface where interface_id = 139
      and interface_code = 'WFO_MY_LEAVE' and application_id = 5 and module_id = 19 and display_order = 40) then
    raise exception 'WFO_PAYSLIPS_ORDER_ROLLBACK_DRIFT: expected My Leave at order 40 in the same module';
  end if;
end $preflight$;
update admin.application_interface set display_order = 10
where interface_id = 144 and interface_code = 'WFO_MY_PAYSLIPS' and display_order = 50;
notify pgrst, 'reload schema';
commit;
