-- Rollback for proposed 20261022100000_wfo_my_payslips_rpc_PROPOSED.sql.
-- Run only if that proposal was applied and these are still the installed function bodies.
begin;
do $guard$
begin
  if to_regprocedure('wfo.fn_my_payslips()') is null
     or to_regprocedure('wfo.fn_my_payslip_detail(uuid)') is null then
    raise exception 'WFO_MY_PAYSLIPS_RPC_ROLLBACK_DRIFT: expected both exact signatures before rollback';
  end if;
end
$guard$;
drop function wfo.fn_my_payslip_detail(uuid);
drop function wfo.fn_my_payslips();
notify pgrst, 'reload schema';
commit;
