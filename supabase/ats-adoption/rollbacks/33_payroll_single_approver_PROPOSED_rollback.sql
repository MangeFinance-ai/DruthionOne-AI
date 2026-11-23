-- Rollback for file 33: restores wfo.fn_wfo_approve_payroll_run to the file-13 text (the maker-checker refusal applies to everyone again) and checks the md5 is 78b7136de226f8faf54605974eef1971.
begin;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_approve_payroll_run(p_run_id uuid)
RETURNS wfo.wfo_payroll_run
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_runby uuid;
  v_n integer;
  v_run wfo.wfo_payroll_run;
begin
  select organization_id, status, run_by_auth_user_id into v_org, v_status, v_runby from wfo.wfo_payroll_run where run_id = p_run_id;
  if not found then raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002'; end if;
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
    raise exception 'Run is % and cannot be approved; only a draft run can be.', v_status using errcode = '23514';
  end if;
  if v_runby is not null and v_runby = auth.uid() then
    raise exception 'You generated this run, so someone else must approve it.' using errcode = '42501';
  end if;
  update wfo.wfo_payslip set status = 'approved', approved_by_auth_user_id = auth.uid(), approved_at = now()
  where run_id = p_run_id and status = 'draft';
  get diagnostics v_n = row_count;
  if v_n = 0 then
    raise exception 'There is no draft payslip to approve.' using errcode = '23514';
  end if;
  update wfo.wfo_payroll_run
  set status = 'processing', approved_at = now(), approved_by_auth_user_id = auth.uid(), updated_at = now()
  where run_id = p_run_id returning * into v_run;
  return v_run;
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_approve_payroll_run(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_approve_payroll_run(uuid) TO authenticated;

do $check$
begin
  if md5(pg_get_functiondef('wfo.fn_wfo_approve_payroll_run(uuid)'::regprocedure)) <> '78b7136de226f8faf54605974eef1971' then
    raise exception 'PAYROLL_APPROVER_ROLLBACK: the restored function does not match md5 78b7136de226f8faf54605974eef1971. Rolling back.';
  end if;
end $check$;

delete from supabase_migrations.schema_migrations where version = '20261102150000';
notify pgrst, 'reload schema';
commit;
