-- ⚠️ PROPOSED -- NOT APPLIED. supabase/ats-adoption/20261111090000_payroll_selected_payslip_actions_PROPOSED.sql
--
-- WHY: the owner, 10 Nov 2026: "for now I can only approve all at once; I don't want it like this." Pay runs gets a row
-- checkbox and an "Actions on selected rows" menu. Approving or publishing the ticked payslips must be ONE database call, so
-- that either every ticked payslip changes or none does, and so that the rules are the server's, not the screen's.
--
-- WHAT IT ADDS (two functions; no table, column, grant-to-role or existing-function change):
--   wfo.fn_wfo_approve_payslips(p_run_id uuid, p_payslip_ids uuid[]) returns jsonb
--   wfo.fn_wfo_publish_payslips(p_run_id uuid, p_payslip_ids uuid[]) returns jsonb
--   Both return {run_id, changed, run_status}.
--
-- RULES (each re-checked inside the function; the screen only mirrors them):
--   - Signed-in active account, no forced password change, the run in the caller's active organization.
--   - APPROVE (approve) or PUBLISH (publish) on MFIN_MONTHLY_PAYROLL through admin.fn_has_interface_privilege_in_org.
--   - 1 to 1000 distinct, non-null ids, every one a payslip of p_run_id. Otherwise nothing changes (P0002 / 23514).
--   - Approve: the run is draft; every ticked payslip is draft. The person who generated the run is refused unless they hold
--     ORG_ADMIN in the run's organization with a usable session: exactly the rule of file 33 for "Approve All" (owner's decision
--     of 2 Nov 2026, one person one account), so ticking every row and approving behaves the same as Approve All.
--   - Publish: the run is draft or processing; every ticked payslip is approved. Each is published through the existing
--     internal wfo.fn_payslip_publish_core (the same snapshot path as Publish All and the single-payslip publish).
--   - The run's status then rolls through the existing wfo.fn_payroll_run_roll_status: processing once no payslip is draft,
--     processed once every payslip is published. A partly approved run stays draft, and Cancel run stays refused once any
--     payslip is approved (unchanged rule).
--   - The run row is locked (FOR UPDATE) first, so two people acting on the same run cannot interleave.
--   - Errors use 28000, 42501, 23514 or P0002 only.
--
-- NOT CHANGED: fn_wfo_approve_payroll_run, fn_wfo_publish_payroll_run, fn_wfo_approve_payslip, fn_wfo_publish_payslip.
--   Note for the owner: the single-payslip fn_wfo_approve_payslip still refuses the run's generator even for an organization
--   admin (file 33 changed only the run-level function). The screen uses the new set function for ticked rows, so this file
--   does not depend on that, but the two rules differ until a later file aligns them.
--
-- SAFETY: one transaction; the preflight raises PAYROLL_SELECTED_ACTIONS_DRIFT if a dependency is missing, the two functions
-- already exist, or the ledger row is present. The postcheck confirms SECURITY DEFINER, the fixed search_path and EXECUTE to
-- authenticated only. Records itself as ledger version 20261111090000 (name payroll_selected_payslip_actions).
-- Apply ORDER: this file first, then deploy the app (the app calls these functions only when rows are ticked; Approve All
-- and Publish All keep working without them).
-- Rollback: rollbacks/20261111090000_payroll_selected_payslip_actions_PROPOSED_rollback.sql
-- Verify:   20261111090000_payroll_selected_payslip_actions_VERIFY.sql (read-only)
-- Local test: tests/payroll_selected_payslip_actions_pglite.mjs

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261111090000') then
    raise exception 'PAYROLL_SELECTED_ACTIONS_DRIFT: ledger row 20261111090000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_wfo_approve_payslips(uuid, uuid[])') is not null or to_regprocedure('wfo.fn_wfo_publish_payslips(uuid, uuid[])') is not null then
    raise exception 'PAYROLL_SELECTED_ACTIONS_DRIFT: a selected-payslip function already exists. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_payslip_publish_core(uuid)') is null or to_regprocedure('wfo.fn_payroll_run_roll_status(uuid)') is null
     or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null or to_regprocedure('admin.fn_session_account_usable()') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null or to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint, text[], text)') is null then
    raise exception 'PAYROLL_SELECTED_ACTIONS_DRIFT: a function this file calls is missing (files 13 and 33 must be applied). Nothing was changed.';
  end if;
end
$preflight$;

-- Shared checks for both functions: session, password change, organization, privilege, the id list and the run.
-- Internal helper: not executable by any client role.
create function wfo.fn_payroll_selected_payslips_check(p_run_id uuid, p_payslip_ids uuid[], p_privilege text)
returns wfo.wfo_payroll_run
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_run wfo.wfo_payroll_run;
  v_n integer;
  v_found integer;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select * into v_run from wfo.wfo_payroll_run where run_id = p_run_id for update;
  if not found then raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002'; end if;
  if v_run.organization_id is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_run.organization_id, array['MFIN_MONTHLY_PAYROLL'], p_privilege) then
    raise exception 'You do not have % permission on Pay runs.', p_privilege using errcode = '42501';
  end if;

  v_n := coalesce(cardinality(p_payslip_ids), 0);
  if v_n = 0 then
    raise exception 'Select at least one payslip.' using errcode = '23514';
  end if;
  if v_n > 1000 then
    raise exception 'Select at most 1000 payslips at a time.' using errcode = '23514';
  end if;
  if array_position(p_payslip_ids, null) is not null then
    raise exception 'The selection contains an empty payslip id.' using errcode = '23514';
  end if;
  if (select count(distinct x) from unnest(p_payslip_ids) x) <> v_n then
    raise exception 'The selection lists a payslip more than once.' using errcode = '23514';
  end if;
  select count(*) into v_found from wfo.wfo_payslip p where p.run_id = p_run_id and p.payslip_id = any (p_payslip_ids);
  if v_found <> v_n then
    raise exception '% of the selected payslips are not in this run. Nothing was changed.', v_n - v_found using errcode = 'P0002';
  end if;
  return v_run;
end;
$function$;
revoke all on function wfo.fn_payroll_selected_payslips_check(uuid, uuid[], text) from public, anon, authenticated;

create function wfo.fn_wfo_approve_payslips(p_run_id uuid, p_payslip_ids uuid[])
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_run wfo.wfo_payroll_run;
  v_not_draft integer;
  v_n integer;
begin
  v_run := wfo.fn_payroll_selected_payslips_check(p_run_id, p_payslip_ids, 'APPROVE');
  if v_run.status <> 'draft' then
    raise exception 'Run is % and its payslips cannot be approved; only a draft run can be.', v_run.status using errcode = '23514';
  end if;
  select count(*) into v_not_draft from wfo.wfo_payslip where payslip_id = any (p_payslip_ids) and status <> 'draft';
  if v_not_draft > 0 then
    raise exception '% of the selected payslips are not draft; only draft payslips can be approved. Nothing was changed.', v_not_draft using errcode = '23514';
  end if;
  -- The maker-checker rule of file 33 (owner's decision of 2 Nov 2026): the generator is refused unless an organization admin.
  if v_run.run_by_auth_user_id is not null and v_run.run_by_auth_user_id = auth.uid()
     and not (admin.fn_session_account_usable()
              and exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
                          where ur.auth_user_id = auth.uid() and ur.organization_id = v_run.organization_id and ur.status
                            and r.role_code = 'ORG_ADMIN' and r.status)) then
    raise exception 'You generated this run, so someone else must approve it.' using errcode = '42501';
  end if;
  update wfo.wfo_payslip set status = 'approved', approved_by_auth_user_id = auth.uid(), approved_at = now()
  where payslip_id = any (p_payslip_ids) and status = 'draft';
  get diagnostics v_n = row_count;
  perform wfo.fn_payroll_run_roll_status(p_run_id);
  return jsonb_build_object('run_id', p_run_id, 'changed', v_n,
    'run_status', (select status from wfo.wfo_payroll_run where run_id = p_run_id));
end;
$function$;
revoke all on function wfo.fn_wfo_approve_payslips(uuid, uuid[]) from public, anon;
grant execute on function wfo.fn_wfo_approve_payslips(uuid, uuid[]) to authenticated;

create function wfo.fn_wfo_publish_payslips(p_run_id uuid, p_payslip_ids uuid[])
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_run wfo.wfo_payroll_run;
  v_not_approved integer;
  v_id uuid;
  v_n integer := 0;
begin
  v_run := wfo.fn_payroll_selected_payslips_check(p_run_id, p_payslip_ids, 'PUBLISH');
  if v_run.status not in ('draft', 'processing') then
    raise exception 'Run is % and its payslips cannot be published.', v_run.status using errcode = '23514';
  end if;
  select count(*) into v_not_approved from wfo.wfo_payslip where payslip_id = any (p_payslip_ids) and status <> 'approved';
  if v_not_approved > 0 then
    raise exception '% of the selected payslips are not approved; only approved payslips can be published. Nothing was changed.', v_not_approved using errcode = '23514';
  end if;
  for v_id in select payslip_id from wfo.wfo_payslip where payslip_id = any (p_payslip_ids) order by payslip_id loop
    perform wfo.fn_payslip_publish_core(v_id);
    v_n := v_n + 1;
  end loop;
  perform wfo.fn_payroll_run_roll_status(p_run_id);
  return jsonb_build_object('run_id', p_run_id, 'changed', v_n,
    'run_status', (select status from wfo.wfo_payroll_run where run_id = p_run_id));
end;
$function$;
revoke all on function wfo.fn_wfo_publish_payslips(uuid, uuid[]) from public, anon;
grant execute on function wfo.fn_wfo_publish_payslips(uuid, uuid[]) to authenticated;

insert into supabase_migrations.schema_migrations (version, name) values ('20261111090000', 'payroll_selected_payslip_actions');

do $postcheck$
declare
  v_fn text;
begin
  foreach v_fn in array array['wfo.fn_wfo_approve_payslips(uuid, uuid[])', 'wfo.fn_wfo_publish_payslips(uuid, uuid[])'] loop
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_fn))
       or not (select coalesce(proconfig, '{}') @> array['search_path=wfo, pg_temp'] from pg_proc where oid = to_regprocedure(v_fn))
       or has_function_privilege('anon', v_fn, 'execute')
       or not has_function_privilege('authenticated', v_fn, 'execute')
       or exists (select 1 from pg_proc p, aclexplode(p.proacl) e where p.oid = to_regprocedure(v_fn) and e.grantee = 0) then
      raise exception 'PAYROLL_SELECTED_ACTIONS_DRIFT: postcheck failed for %: definer, search_path or grants are wrong. Rolling back.', v_fn;
    end if;
  end loop;
  if has_function_privilege('authenticated', 'wfo.fn_payroll_selected_payslips_check(uuid, uuid[], text)', 'execute')
     or has_function_privilege('anon', 'wfo.fn_payroll_selected_payslips_check(uuid, uuid[], text)', 'execute') then
    raise exception 'PAYROLL_SELECTED_ACTIONS_DRIFT: postcheck failed: the internal check helper is client-callable. Rolling back.';
  end if;
end
$postcheck$;

notify pgrst, 'reload schema';

commit;
