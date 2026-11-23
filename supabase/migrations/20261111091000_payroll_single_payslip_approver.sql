-- ⚠️ PROPOSED -- NOT APPLIED. supabase/ats-adoption/20261111091000_payroll_single_payslip_approver_PROPOSED.sql
--
-- WHY: one approval rule everywhere. File 33 (2 Nov 2026, owner's decision: one person, one account) lets an organization admin
-- approve a run they generated through Approve All, and 20261111090000 does the same for approving selected payslips. The
-- single-payslip Approve (the payslip drawer, wfo.fn_wfo_approve_payslip) still refused them, so the same person could approve
-- every payslip at once but not one at a time.
--
-- WHAT IT CHANGES: wfo.fn_wfo_approve_payslip(uuid) only. The refusal "You generated this run, so someone else must approve it."
-- is skipped when the caller holds an active ORG_ADMIN role in the payslip's organization and admin.fn_session_account_usable().
-- EVERYONE ELSE WHO GENERATED THE RUN IS STILL REFUSED. Every other line is identical to file 13 (session, password change,
-- organization, APPROVE privilege, draft-only, the update and the run roll-up). Grants are unchanged.
--
-- GUARD: the live definition's md5 must be 0c8d4bdf4e1359d479726279f679d43c (read live on 10 Nov 2026 by docs/program/audit-queries.sql; the file-13
-- text produces exactly this value on a local database). Anything else stops the file (PAYROLL_SINGLE_APPROVER_DRIFT).
-- Records itself as ledger version 20261111091000 (name payroll_single_payslip_approver).
-- Rollback: rollbacks/20261111091000_payroll_single_payslip_approver_PROPOSED_rollback.sql restores the file-13 text and checks the md5 again.
-- Verify:   20261111091000_payroll_single_payslip_approver_VERIFY.sql (read-only). Local test: tests/payroll_single_payslip_approver_pglite.mjs
-- Like file 33: DROP THIS (run its rollback) WHEN A SECOND APPROVER EXISTS in the organization and the control should be strict again.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261111091000') then
    raise exception 'PAYROLL_SINGLE_APPROVER_DRIFT: ledger row 20261111091000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_wfo_approve_payslip(uuid)') is null then
    raise exception 'PAYROLL_SINGLE_APPROVER_DRIFT: wfo.fn_wfo_approve_payslip(uuid) is missing (apply file 13 first). Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_session_account_usable()') is null then
    raise exception 'PAYROLL_SINGLE_APPROVER_DRIFT: admin.fn_session_account_usable() is missing. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = 'wfo.fn_wfo_approve_payslip(uuid)'::regprocedure) <> '0c8d4bdf4e1359d479726279f679d43c' then
    raise exception 'PAYROLL_SINGLE_APPROVER_DRIFT: fn_wfo_approve_payslip changed since 10 Nov 2026 (md5 %). Re-read it and review before applying. Nothing was changed.',
      (select md5(prosrc) from pg_proc where oid = 'wfo.fn_wfo_approve_payslip(uuid)'::regprocedure);
  end if;
end
$preflight$;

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
  -- Owner's decision of 2 Nov 2026 (one person, one account), as file 33 applies it to Approve All and file 20261111090000 to
  -- approving selected payslips: the maker-checker refusal is skipped for an organization admin of the payslip's organization.
  if v_runby is not null and v_runby = auth.uid()
     and not (admin.fn_session_account_usable()
              and exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
                          where ur.auth_user_id = auth.uid() and ur.organization_id = v_org and ur.status and r.role_code = 'ORG_ADMIN' and r.status)) then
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

insert into supabase_migrations.schema_migrations (version, name) values ('20261111091000', 'payroll_single_payslip_approver');

do $postcheck$
declare v_def text := pg_get_functiondef('wfo.fn_wfo_approve_payslip(uuid)'::regprocedure);
begin
  if position('ORG_ADMIN' in v_def) = 0 or position('You generated this run, so someone else must approve it.' in v_def) = 0 then
    raise exception 'PAYROLL_SINGLE_APPROVER_DRIFT: postcheck failed, the function is not as intended. Rolling back.';
  end if;
  if not (select prosecdef from pg_proc where oid = 'wfo.fn_wfo_approve_payslip(uuid)'::regprocedure)
     or has_function_privilege('anon', 'wfo.fn_wfo_approve_payslip(uuid)', 'execute')
     or exists (select 1 from pg_proc p, aclexplode(p.proacl) e where p.oid = 'wfo.fn_wfo_approve_payslip(uuid)'::regprocedure and e.grantee = 0)
     or not has_function_privilege('authenticated', 'wfo.fn_wfo_approve_payslip(uuid)', 'execute') then
    raise exception 'PAYROLL_SINGLE_APPROVER_DRIFT: postcheck failed, security definer or execute grants are wrong. Rolling back.';
  end if;
end
$postcheck$;

notify pgrst, 'reload schema';

commit;
