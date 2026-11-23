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
  -- Owner's decision of 2 Nov 2026 (one person, one account): the maker-checker refusal is skipped for an organization admin of this run's organization.
  -- The check is modelled on mfin.fn_mfin_can_reveal_bank: an active user_role holding an active ORG_ADMIN role in that organization, and a usable session account.
  if v_runby is not null and v_runby = auth.uid()
     and not (admin.fn_session_account_usable()
              and exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
                          where ur.auth_user_id = auth.uid() and ur.organization_id = v_org and ur.status and r.role_code = 'ORG_ADMIN' and r.status)) then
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
$function$
