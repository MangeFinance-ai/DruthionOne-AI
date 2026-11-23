-- supabase/ats-adoption/rollbacks/20261111091000_payroll_single_payslip_approver_PROPOSED_rollback.sql
-- Restores wfo.fn_wfo_approve_payslip(uuid) to the file-13 text (the generator is refused, organization admins included) and
-- removes the ledger row. No data changes. Refuses if the live function is not the one this file's PROPOSED installed.

begin;

do $pre$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261111091000') then
    raise exception 'PAYROLL_SINGLE_APPROVER_ROLLBACK_DRIFT: ledger row 20261111091000 is absent; the file was never applied. Nothing was changed.';
  end if;
  if position('ORG_ADMIN' in pg_get_functiondef('wfo.fn_wfo_approve_payslip(uuid)'::regprocedure)) = 0 then
    raise exception 'PAYROLL_SINGLE_APPROVER_ROLLBACK_DRIFT: the live function is not the patched version. Nothing was changed.';
  end if;
end
$pre$;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_approve_payslip(p_payslip_id uuid)
RETURNS wfo.wfo_payslip
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_run_id uuid;
  v_runby uuid;
  v_row wfo.wfo_payslip;
begin
  select p.organization_id, p.status, p.run_id, r.run_by_auth_user_id into v_org, v_status, v_run_id, v_runby
  from wfo.wfo_payslip p left join wfo.wfo_payroll_run r on r.run_id = p.run_id where p.payslip_id = p_payslip_id;
  if not found then raise exception 'Payslip % does not exist.', p_payslip_id using errcode = 'P0002'; end if;
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'APPROVE') then
    raise exception 'You do not have APPROVE permission on Monthly Payroll.' using errcode = '42501';
  end if;

  if v_status <> 'draft' then
    raise exception 'Payslip % is % and cannot be approved; only a draft payslip can be.', p_payslip_id, v_status using errcode = '23514';
  end if;
  if v_runby is not null and v_runby = auth.uid() then
    raise exception 'You generated this run, so someone else must approve it.' using errcode = '42501';
  end if;
  update wfo.wfo_payslip set status = 'approved', approved_by_auth_user_id = auth.uid(), approved_at = now()
  where payslip_id = p_payslip_id returning * into v_row;
  if v_run_id is not null then perform wfo.fn_payroll_run_roll_status(v_run_id); end if;
  return v_row;
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_approve_payslip(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_approve_payslip(uuid) TO authenticated;

delete from supabase_migrations.schema_migrations where version = '20261111091000';

do $post$
begin
  if (select md5(prosrc) from pg_proc where oid = 'wfo.fn_wfo_approve_payslip(uuid)'::regprocedure) <> '0c8d4bdf4e1359d479726279f679d43c' then
    raise exception 'PAYROLL_SINGLE_APPROVER_ROLLBACK_DRIFT: the restored function does not match file 13 (md5 0c8d4bdf4e1359d479726279f679d43c). Rolling back.';
  end if;
end
$post$;

notify pgrst, 'reload schema';

commit;
