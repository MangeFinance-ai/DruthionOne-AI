-- supabase/ats-adoption/rollbacks/payroll_c1_revoke_anon_execute_REVIEW_rollback.sql
--
-- Restores the EXECUTE access that existed before payroll_c1_revoke_anon_execute_REVIEW.sql:
-- PUBLIC, anon and authenticated could execute all six functions (live state read on 10 Nov 2026).
-- Grants only. One transaction. Refuses if a function is missing.

begin;

do $pre$
declare
  v_fn text;
begin
  foreach v_fn in array array[
    'mfin.fn_mfin_bank_account_reveal(uuid)',
    'mfin.fn_mfin_bank_account_save(jsonb, uuid)',
    'mfin.fn_mfin_bank_account_set_status(uuid, text, text)',
    'mfin.fn_mfin_import_bank_accounts(text, jsonb, boolean)',
    'wfo.fn_my_leave_dashboard()',
    'wfo.fn_decide_timesheet(uuid, text, text)'
  ] loop
    if to_regprocedure(v_fn) is null then
      raise exception 'PAYROLL_C1_GRANTS_ROLLBACK_DRIFT: % does not exist. Nothing was changed.', v_fn;
    end if;
  end loop;
end
$pre$;

grant execute on function mfin.fn_mfin_bank_account_reveal(uuid)                  to public, anon, authenticated;
grant execute on function mfin.fn_mfin_bank_account_save(jsonb, uuid)             to public, anon, authenticated;
grant execute on function mfin.fn_mfin_bank_account_set_status(uuid, text, text)  to public, anon, authenticated;
grant execute on function mfin.fn_mfin_import_bank_accounts(text, jsonb, boolean) to public, anon, authenticated;
grant execute on function wfo.fn_my_leave_dashboard()                             to public, anon, authenticated;
grant execute on function wfo.fn_decide_timesheet(uuid, text, text)               to public, anon, authenticated;

notify pgrst, 'reload schema';

commit;
