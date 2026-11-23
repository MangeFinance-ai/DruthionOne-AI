-- ROLLBACK for file 76 (ledger 20261119076000). PROPOSED, NOT APPLIED.
-- Restores wfo.check_payslip_lock() BYTE FOR BYTE from the live definition of 19 Nov 2026 (live-snapshots/LIVE-wfo.check_payslip_lock-2026-11-19.sql), asserts its md5 equals the baseline,
-- then drops the objects file 76 created, in reverse order. REFUSES while any payroll posting or exclusion row exists: a posted journal is never deleted, and these rows are its audit trail.
-- If a posting exists, reverse it first; the reversal still leaves rows here, so this rollback stays refused. Use it only before the first real posting, or after the owner decides to discard test data by hand.
-- Refuses if a later payroll file is applied (those files call these functions and tables).
begin;
do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119076000') then
    raise exception 'PAY76_ROLLBACK_DRIFT: ledger row 20261119076000 is not there; file 76 is not applied. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119076000' and name in ('payroll_salary_payments', 'payroll_statutory_ledger', 'payroll_tax_engine_a', 'payroll_reports', 'payroll_interfaces', 'payroll_hardening')) then
    raise exception 'PAY76_ROLLBACK_REFUSED: a later payroll file is applied and uses these objects. Roll that back first. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.payroll_run_posting) or exists (select 1 from mfin.payroll_run_posting_exclusion) then
    raise exception 'PAY76_ROLLBACK_REFUSED: payroll posting or exclusion rows exist. They are the audit trail of posted journals and are never deleted here. Nothing was changed.';
  end if;
end $preflight$;

CREATE OR REPLACE FUNCTION wfo.check_payslip_lock()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
DECLARE
  v_status TEXT;
BEGIN
  IF TG_OP = 'DELETE' THEN
    SELECT status INTO v_status
      FROM wfo.wfo_payslip WHERE payslip_id = OLD.payslip_id;
    IF v_status = 'published' THEN
      RAISE EXCEPTION
        'Cannot delete lines of a published payslip (payslip_id: %)', OLD.payslip_id;
    END IF;
    RETURN OLD;
  END IF;

  SELECT status INTO v_status
    FROM wfo.wfo_payslip WHERE payslip_id = NEW.payslip_id;
  IF v_status = 'published' THEN
    RAISE EXCEPTION
      'Cannot modify lines of a published payslip (payslip_id: %)', NEW.payslip_id;
  END IF;
  RETURN NEW;
END;
$function$;

do $postcheck$
begin
  if (select md5(prosrc) from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'check_payslip_lock') is distinct from '002bb24c25970765a1390661a649316d' then
    raise exception 'PAY76_ROLLBACK_POSTCHECK: the restored lock function does not have its baseline md5. Rolling back this rollback.';
  end if;
end $postcheck$;

drop function mfin.fn_mfin_payroll_integration_errors(bigint, date);
drop function mfin.fn_mfin_payroll_exclude_run(uuid, text);
drop function mfin.fn_mfin_payroll_reverse_posting(uuid, date, text);
drop function mfin.fn_mfin_payroll_post_run(uuid, date, text);
drop function mfin.fn_mfin_payroll_post_preview(uuid, date, boolean);
drop function mfin.fn_mfin_payroll_post_check(uuid, date, text);
drop function mfin.fn_mfin_payroll_build_lines(uuid);
drop function mfin.fn_mfin_payroll_run_is_posted(uuid);
drop view mfin.v_payroll_effective_deduction;
drop table mfin.payroll_run_posting_exclusion;
drop table mfin.payroll_posting_line;
drop table mfin.payroll_run_posting;
drop function mfin.fn_mfin_guard_payroll_run_posting();
drop function mfin.fn_mfin_guard_payroll_posting_line();
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261119076000';
commit;
