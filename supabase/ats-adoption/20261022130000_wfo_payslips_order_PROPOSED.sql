-- PROPOSED ONLY. Place My Payslips after My Leave in the employee WFO navigation.
-- Rollback: supabase/ats-adoption/rollbacks/20261022130000_wfo_payslips_order_PROPOSED_rollback.sql
begin;
do $preflight$
begin
  if not exists (select 1 from admin.application_interface where interface_id = 144
      and interface_code = 'WFO_MY_PAYSLIPS' and application_id = 5 and module_id = 19
      and route = '/wfo/payslips' and display_order = 10 and status = true) then
    raise exception 'WFO_PAYSLIPS_ORDER_DRIFT: expected live interface row 144 at order 10';
  end if;
  if not exists (select 1 from admin.application_interface where interface_id = 139
      and interface_code = 'WFO_MY_LEAVE' and application_id = 5 and module_id = 19
      and display_order = 40 and status = true) then
    raise exception 'WFO_PAYSLIPS_ORDER_DRIFT: expected live My Leave row 139 at order 40';
  end if;
end $preflight$;
update admin.application_interface set display_order = 50
where interface_id = 144 and interface_code = 'WFO_MY_PAYSLIPS' and display_order = 10;
notify pgrst, 'reload schema';
commit;
