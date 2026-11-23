-- ⚠️ PROPOSED -- NOT APPLIED. Payroll build, file 33: THE SINGLE-APPROVER CHANGE.
--
-- THIS RELAXES A FINANCIAL CONTROL BY THE OWNER'S DECISION OF 2 NOV 2026 (ONE PERSON, ONE ACCOUNT).
-- DROP THIS FILE OR RUN ITS ROLLBACK WHEN A SECOND APPROVER EXISTS.
--
-- WHAT IT CHANGES: wfo.fn_wfo_approve_payroll_run(uuid) refused the person who generated the run ("You generated this run, so someone else must approve it.", 42501).
-- After this file that refusal is skipped when the caller holds the ORG_ADMIN role in the run's organization (an active admin.user_role with an active ORG_ADMIN role in that
-- organization, and admin.fn_session_account_usable()). EVERYONE ELSE IS STILL REFUSED. Every other line of the function is identical to file 13 (the APPROVE privilege, the draft-only rule,
-- approving every draft payslip, the 'processing' status). Publish and Cancel are untouched.
-- AUDIT: the run already stores run_by_auth_user_id and approved_by_auth_user_id, so the record shows when the same person prepared and approved it (Pay runs shows a pill for it).
--
-- GUARD: the live definition's md5 must be 78b7136de226f8faf54605974eef1971 (read live on 2 Nov 2026; the file-13 text produces exactly this value on a local database). Anything else stops the file (PAYROLL_APPROVER_DRIFT).
-- Needs file 13 applied and admin.fn_session_account_usable(). Records itself in supabase_migrations.schema_migrations as 20261102150000 (name payroll_single_approver).
-- Rollback: rollbacks/33_payroll_single_approver_PROPOSED_rollback.sql restores the file-13 text and checks the md5 again.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102150000') then
    raise exception 'PAYROLL_APPROVER_DRIFT: ledger row 20261102150000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_wfo_approve_payroll_run(uuid)') is null then
    raise exception 'PAYROLL_APPROVER_DRIFT: wfo.fn_wfo_approve_payroll_run(uuid) is missing (apply file 13 first). Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_session_account_usable()') is null then
    raise exception 'PAYROLL_APPROVER_DRIFT: admin.fn_session_account_usable() is missing. Nothing was changed.';
  end if;
  if md5(pg_get_functiondef('wfo.fn_wfo_approve_payroll_run(uuid)'::regprocedure)) <> '78b7136de226f8faf54605974eef1971' then
    raise exception 'PAYROLL_APPROVER_DRIFT: fn_wfo_approve_payroll_run changed since 2 Nov 2026 (md5 %). Re-read it and review before applying. Nothing was changed.',
      md5(pg_get_functiondef('wfo.fn_wfo_approve_payroll_run(uuid)'::regprocedure));
  end if;
end $preflight$;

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
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_approve_payroll_run(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_approve_payroll_run(uuid) TO authenticated;

do $postcheck$
declare v_def text := pg_get_functiondef('wfo.fn_wfo_approve_payroll_run(uuid)'::regprocedure);
begin
  if position('ORG_ADMIN' in v_def) = 0 or position('You generated this run, so someone else must approve it.' in v_def) = 0 then
    raise exception 'PAYROLL_APPROVER_DRIFT: postcheck failed, the function is not as intended. Rolling back.';
  end if;
  if not (select prosecdef from pg_proc where oid = 'wfo.fn_wfo_approve_payroll_run(uuid)'::regprocedure) or has_function_privilege('anon', 'wfo.fn_wfo_approve_payroll_run(uuid)', 'execute')
     or has_function_privilege('public', 'wfo.fn_wfo_approve_payroll_run(uuid)', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_wfo_approve_payroll_run(uuid)', 'execute') then
    raise exception 'PAYROLL_APPROVER_DRIFT: postcheck failed, security definer or execute grants are wrong. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102150000', 'payroll_single_approver');

commit;
