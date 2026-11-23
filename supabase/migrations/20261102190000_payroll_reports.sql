-- PROPOSED -- NOT APPLIED. Payroll build, file 37: the Payroll reports (S5), including THE BANK SHEET. *** SECURITY-SENSITIVE: THE BANK SHEET RETURNS FULL ACCOUNT NUMBERS. FLAG FOR SECURITY REVIEW BEFORE APPLYING. ***
-- Records itself in supabase_migrations.schema_migrations as 20261102190000 (name payroll_reports). Apply BEFORE the app deploy. Needs files 27 (bank accounts) and 20 (download log, register) applied.
--
-- WHAT IT ADDS (every function is SECURITY DEFINER, fixed search_path, EXECUTE for authenticated only, and rechecks the session, the password-change flag, the caller's active organization and the privilege):
--   wfo.fn_payroll_report_runs(p_organization_id bigint)               the runs for the Reports run selector, newest first. READ on MFIN_PAYROLL_REPORTS. (Added: the existing run list is gated on Pay runs, and a Reports user need not hold that.)
--   wfo.fn_payroll_report_variance(p_run_id uuid, p_threshold numeric default 10)   each person's net pay against the PREVIOUS NON-CANCELLED run, the change in money and percent, a flag above the threshold. No previous run: no rows.
--   wfo.fn_payroll_report_payslip_status(p_run_id uuid)                 person, payslip status, approved and published time, DOWNLOAD COUNT from the download log (nothing records an "open").
--   wfo.fn_payroll_report_run_audit(p_run_id uuid)                      who created, approved and published the run and when, and a flag when the preparer and the approver are the same person. A cancelled run has no cancelled_at: status and updated_at are returned.
--   wfo.fn_payroll_bank_sheet(p_run_id uuid)                            *** FULL ACCOUNT NUMBERS *** see below.
--   wfo.fn_payroll_report_pay_history(p_employee_id uuid default null)  effective-dated pay rows with the reason and who changed them (one person, or everyone in the caller's organization).
--   wfo.fn_payroll_report_deduction_summary(p_run_id uuid)              each deduction type: people, total, statutory or not (code), borne by.
--   wfo.fn_payroll_report_department_cost(p_run_id uuid)                gross, deductions, net, employer cost and share per department, plus employee_number -> department for the register's department filter.
-- NOT REWRITTEN: wfo.fn_payroll_register (file 20) is reused as it is. It is gated on EXPORT of MFIN_MONTHLY_PAYROLL and writes a 'register_csv' download-log row on EVERY call, so opening the register on screen is logged as an export.
-- "Missing details" reuses wfo.fn_payroll_readiness (file 31) and needs READ on Payroll home, Run payroll or Pay runs.
-- Every function rejects a run (or employee) of another organization with 42501, and a run that does not exist with P0002. Plain rows and jsonb; no secrets except the bank sheet.
--
-- THE BANK SHEET (wfo.fn_payroll_bank_sheet) -- WHAT A REVIEWER MUST CHECK
--   * Only for a run in processing or processed (approved); a draft or cancelled run is refused 23514.
--   * Needs READ, DOWNLOAD and EXPORT on MFIN_PAYROLL_REPORTS AND mfin.fn_mfin_can_reveal_bank(organization, 'EMPLOYEE') (live, SECURITY DEFINER; true for a usable session account holding an active ORG_ADMIN or
--     FINAD role in that organization). That function is NOT in the repo: the local tests stub it with exactly that rule. Without the reveal rule the call is refused 42501.
--   * Decrypts with mfin.fn_mfin_bank_decrypt(bytea) -> text (the counterpart of the encrypt helper file 27 uses; the preflight refuses if that signature is not live).
--   * Writes ONE audit row to wfo.wfo_payroll_download_log (kind 'bank_sheet', run, actor, time) BEFORE any number is returned. The audit row never holds a number. The write and the read are one transaction:
--     if the function fails, the audit row is rolled back with it and nothing was released.
--   * RATE LIMIT: at most 20 calls per user per 10 minutes, counted from that user's 'bank_sheet' rows in the log. Over the limit raises 42501 ("Too many bank sheet downloads...").
--     (WFO-RULES allows only 28000, 42501, 23514, 23505 and P0002; 42501 is the closest: the caller is not allowed to do this right now.)
--   * A person with no active bank account comes back as a row flagged "Missing bank account" (and no number), never dropped.
--   * To allow it, this file REPLACES the CHECK wfo_payroll_download_log_kind_check with one that also allows 'bank_sheet', behind a preflight that raises unless the live definition is exactly
--     CHECK ((kind = ANY (ARRAY['payslip_pdf'::text, 'register_csv'::text]))). The rollback restores the two-value check and REFUSES while any 'bank_sheet' audit row exists (archive them deliberately first).
--
-- Errors: 28000 (no usable session or password change required), 42501 (another organization, or no privilege, or the bank-sheet rate limit), 23514 (not allowed in this state), P0002 (no such run).

begin;

do $preflight$
declare v_missing text[] := '{}'; v_t text; v_c text; v_def text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102190000') then
    raise exception 'PAYROLL_REPORTS_DRIFT: ledger row 20261102190000 already exists; this file is already applied. Nothing was changed.';
  end if;
  foreach v_t in array array['wfo.wfo_payroll_run', 'wfo.wfo_payslip', 'wfo.wfo_payslip_deduction', 'wfo.wfo_employee', 'wfo.wfo_employee_compensation', 'wfo.wfo_employee_bank_account',
                             'wfo.wfo_payroll_download_log', 'wfo.wfo_department', 'admin.organization'] loop
    if to_regclass(v_t) is null then v_missing := array_append(v_missing, v_t); end if;
  end loop;
  if cardinality(v_missing) > 0 then
    raise exception 'PAYROLL_REPORTS_DRIFT: missing objects: % (files 20 and 27 must be applied first). Nothing was changed.', array_to_string(v_missing, ', ');
  end if;
  foreach v_c in array array['wfo_employee.department_id', 'wfo_employee.auth_user_id', 'wfo_department.department_id', 'wfo_department.department_name', 'wfo_department.organization_id',
                             'wfo_payroll_run.updated_at', 'wfo_payroll_run.created_at', 'wfo_payroll_run.run_by_auth_user_id', 'wfo_payroll_run.approved_by_auth_user_id', 'wfo_payroll_run.published_by_auth_user_id',
                             'wfo_employee_compensation.change_reason', 'wfo_employee_compensation.created_by_auth_user_id', 'wfo_employee_compensation.updated_by_auth_user_id',
                             'wfo_employee_bank_account.account_number_enc', 'wfo_employee_bank_account.bank_name', 'wfo_employee_bank_account.ifsc', 'wfo_payroll_download_log.actor_auth_user_id',
                             'wfo_payslip_deduction.is_statutory', 'wfo_payslip_deduction.statutory_code', 'wfo_payslip_deduction.borne_by'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = split_part(v_c, '.', 1) and column_name = split_part(v_c, '.', 2)) then
      v_missing := array_append(v_missing, v_c);
    end if;
  end loop;
  if cardinality(v_missing) > 0 then
    raise exception 'PAYROLL_REPORTS_DRIFT: missing columns: %. Nothing was changed.', array_to_string(v_missing, ', ');
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception 'PAYROLL_REPORTS_DRIFT: an admin helper is missing. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_payroll_register(uuid)') is null or to_regprocedure('wfo.fn_payroll_readiness(bigint,date)') is null then
    raise exception 'PAYROLL_REPORTS_DRIFT: wfo.fn_payroll_register (file 20) or wfo.fn_payroll_readiness (file 31) is missing. Nothing was changed.';
  end if;
  -- the two mfin helpers the bank sheet stands on: the decrypt counterpart of file 27's encrypt, and the reveal rule
  if to_regprocedure('mfin.fn_mfin_bank_decrypt(bytea)') is null then
    raise exception 'PAYROLL_REPORTS_DRIFT: mfin.fn_mfin_bank_decrypt(bytea) is not live. The bank sheet cannot be built on a signature nobody has read. Nothing was changed.';
  end if;
  if (select pg_get_function_result(to_regprocedure('mfin.fn_mfin_bank_decrypt(bytea)'))) <> 'text' then
    raise exception 'PAYROLL_REPORTS_DRIFT: mfin.fn_mfin_bank_decrypt(bytea) does not return text. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_can_reveal_bank(bigint,text)') is null then
    raise exception 'PAYROLL_REPORTS_DRIFT: mfin.fn_mfin_can_reveal_bank(bigint,text) is not live. Nothing was changed.';
  end if;
  if (select pg_get_function_result(to_regprocedure('mfin.fn_mfin_can_reveal_bank(bigint,text)'))) <> 'boolean' then
    raise exception 'PAYROLL_REPORTS_DRIFT: mfin.fn_mfin_can_reveal_bank(bigint,text) does not return boolean. Nothing was changed.';
  end if;
  -- the download-log kind check must be exactly the two-value one this file replaces
  select pg_get_constraintdef(c.oid) into v_def from pg_constraint c where c.conrelid = 'wfo.wfo_payroll_download_log'::regclass and c.conname = 'wfo_payroll_download_log_kind_check';
  if v_def is distinct from 'CHECK ((kind = ANY (ARRAY[''payslip_pdf''::text, ''register_csv''::text])))' then
    raise exception 'PAYROLL_REPORTS_DRIFT: wfo_payroll_download_log_kind_check is % (expected the two-value check). Nothing was changed.', coalesce(v_def, 'missing');
  end if;
  if exists (select 1 from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_payroll_report_runs', 'fn_payroll_report_variance', 'fn_payroll_report_payslip_status', 'fn_payroll_report_run_audit',
             'fn_payroll_bank_sheet', 'fn_payroll_report_pay_history', 'fn_payroll_report_deduction_summary', 'fn_payroll_report_department_cost')) then
    raise exception 'PAYROLL_REPORTS_DRIFT: one of the report functions already exists. Nothing was changed.';
  end if;
end $preflight$;

-- the audit kind for the bank sheet
alter table wfo.wfo_payroll_download_log drop constraint wfo_payroll_download_log_kind_check;
alter table wfo.wfo_payroll_download_log add constraint wfo_payroll_download_log_kind_check check (kind in ('payslip_pdf', 'register_csv', 'bank_sheet'));

create function wfo.fn_payroll_report_runs(p_organization_id bigint) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_rows jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if p_organization_id is null or p_organization_id is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_REPORTS'], 'READ') then
    raise exception 'You do not have READ permission on Payroll reports.' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('run_id', r.run_id, 'payroll_month', coalesce(r.payroll_month, r.period_start), 'status', r.status, 'currency_code', r.currency_code,
           'total_gross', r.total_gross, 'total_net', r.total_net, 'employee_count', r.employee_count, 'created_at', r.created_at)
         order by coalesce(r.payroll_month, r.period_start) desc, r.created_at desc), '[]'::jsonb) into v_rows
  from wfo.wfo_payroll_run r where r.organization_id = p_organization_id;
  return jsonb_build_object('organization_id', p_organization_id, 'runs', v_rows);
end
$f$;

create function wfo.fn_payroll_report_variance(p_run_id uuid, p_threshold numeric default 10) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org bigint;
  v_month date;
  v_status text;
  v_currency text;
  v_created timestamptz;
  v_prev uuid;
  v_prev_month date;
  v_rows jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select r.organization_id, coalesce(r.payroll_month, r.period_start), r.status, r.currency_code, r.created_at into v_org, v_month, v_status, v_currency, v_created
  from wfo.wfo_payroll_run r where r.run_id = p_run_id;
  if not found then
    raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That run is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_REPORTS'], 'READ') then
    raise exception 'You do not have READ permission on Payroll reports.' using errcode = '42501';
  end if;
  if p_threshold is null or p_threshold < 0 then
    raise exception 'The threshold must be zero or more.' using errcode = '23514';
  end if;
  select r.run_id, coalesce(r.payroll_month, r.period_start) into v_prev, v_prev_month
  from wfo.wfo_payroll_run r
  where r.organization_id = v_org and r.status <> 'cancelled' and r.run_id <> p_run_id and (coalesce(r.payroll_month, r.period_start), r.created_at) < (v_month, v_created)
  order by coalesce(r.payroll_month, r.period_start) desc, r.created_at desc limit 1;
  if v_prev is null then
    return jsonb_build_object('run_id', p_run_id, 'previous_run_id', null, 'previous_payroll_month', null, 'threshold', p_threshold, 'currency_code', v_currency, 'rows', '[]'::jsonb);
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('employee_number', x.employee_number, 'employee_name', x.name, 'net_now', x.now_net, 'net_previous', x.prev_net,
           'change', x.change, 'change_percent', x.pct, 'flagged', x.flagged, 'note', x.note) order by x.employee_number), '[]'::jsonb) into v_rows
  from (
    select j.employee_number, j.name, j.now_net, j.prev_net, coalesce(j.now_net, 0) - coalesce(j.prev_net, 0) as change, j.pct, j.note,
           (j.note is not null or abs(coalesce(j.pct, 0)) > p_threshold) as flagged
    from (
      select e.employee_number, btrim(e.first_name || ' ' || e.last_name) as name, c.net_pay as now_net, p.net_pay as prev_net,
             case when c.net_pay is null or p.net_pay is null or p.net_pay = 0 then null else round((c.net_pay - p.net_pay) / p.net_pay * 100, 1) end as pct,
             case when p.employee_id is null then 'New in this run' when c.employee_id is null then 'Not in this run' when coalesce(p.net_pay, 0) = 0 then 'No pay in the previous run' end as note
      from (select pp.employee_id, pp.net_pay from wfo.wfo_payslip pp where pp.run_id = p_run_id) c
      full join (select pp.employee_id, pp.net_pay from wfo.wfo_payslip pp where pp.run_id = v_prev) p on p.employee_id = c.employee_id
      join wfo.wfo_employee e on e.employee_id = coalesce(c.employee_id, p.employee_id)
    ) j
  ) x;
  return jsonb_build_object('run_id', p_run_id, 'previous_run_id', v_prev, 'previous_payroll_month', v_prev_month, 'threshold', p_threshold, 'currency_code', v_currency, 'rows', v_rows);
end
$f$;

create function wfo.fn_payroll_report_payslip_status(p_run_id uuid) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org bigint;
  v_month date;
  v_status text;
  v_currency text;
  v_created timestamptz;
  v_rows jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select r.organization_id, coalesce(r.payroll_month, r.period_start), r.status, r.currency_code, r.created_at into v_org, v_month, v_status, v_currency, v_created
  from wfo.wfo_payroll_run r where r.run_id = p_run_id;
  if not found then
    raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That run is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_REPORTS'], 'READ') then
    raise exception 'You do not have READ permission on Payroll reports.' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('employee_number', e.employee_number, 'employee_name', btrim(e.first_name || ' ' || e.last_name), 'status', p.status,
           'approved_at', p.approved_at, 'published_at', p.published_at,
           'download_count', (select count(*) from wfo.wfo_payroll_download_log l where l.payslip_id = p.payslip_id and l.kind = 'payslip_pdf')) order by e.employee_number), '[]'::jsonb) into v_rows
  from wfo.wfo_payslip p join wfo.wfo_employee e on e.employee_id = p.employee_id where p.run_id = p_run_id and p.organization_id = v_org;
  return jsonb_build_object('run_id', p_run_id, 'run_status', v_status, 'rows', v_rows);
end
$f$;

create function wfo.fn_payroll_report_run_audit(p_run_id uuid) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org bigint;
  v_month date;
  v_status text;
  v_currency text;
  v_created timestamptz;
  v_out jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select r.organization_id, coalesce(r.payroll_month, r.period_start), r.status, r.currency_code, r.created_at into v_org, v_month, v_status, v_currency, v_created
  from wfo.wfo_payroll_run r where r.run_id = p_run_id;
  if not found then
    raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That run is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_REPORTS'], 'READ') then
    raise exception 'You do not have READ permission on Payroll reports.' using errcode = '42501';
  end if;
  select jsonb_build_object('run_id', r.run_id, 'payroll_month', coalesce(r.payroll_month, r.period_start), 'status', r.status, 'created_at', r.created_at, 'updated_at', r.updated_at,
           'created_by', case when r.run_by_auth_user_id is null then null else jsonb_build_object('auth_user_id', r.run_by_auth_user_id, 'display_name', (select btrim(e.first_name || ' ' || e.last_name) from wfo.wfo_employee e where e.auth_user_id = r.run_by_auth_user_id and e.organization_id = v_org limit 1)) end,
           'approved_at', r.approved_at, 'approved_by', case when r.approved_by_auth_user_id is null then null else jsonb_build_object('auth_user_id', r.approved_by_auth_user_id, 'display_name', (select btrim(e.first_name || ' ' || e.last_name) from wfo.wfo_employee e where e.auth_user_id = r.approved_by_auth_user_id and e.organization_id = v_org limit 1)) end,
           'published_at', r.published_at, 'published_by', case when r.published_by_auth_user_id is null then null else jsonb_build_object('auth_user_id', r.published_by_auth_user_id, 'display_name', (select btrim(e.first_name || ' ' || e.last_name) from wfo.wfo_employee e where e.auth_user_id = r.published_by_auth_user_id and e.organization_id = v_org limit 1)) end,
           'same_person', (r.run_by_auth_user_id is not null and r.run_by_auth_user_id = r.approved_by_auth_user_id)) into v_out
  from wfo.wfo_payroll_run r where r.run_id = p_run_id;
  return v_out;
end
$f$;

create function wfo.fn_payroll_bank_sheet(p_run_id uuid) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org bigint;
  v_month date;
  v_status text;
  v_currency text;
  v_created timestamptz;
  v_rows jsonb;
  v_recent integer;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select r.organization_id, coalesce(r.payroll_month, r.period_start), r.status, r.currency_code, r.created_at into v_org, v_month, v_status, v_currency, v_created
  from wfo.wfo_payroll_run r where r.run_id = p_run_id;
  if not found then
    raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That run is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_REPORTS'], 'READ') then
    raise exception 'You do not have READ permission on Payroll reports.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_REPORTS'], 'DOWNLOAD') then
    raise exception 'You do not have DOWNLOAD permission on Payroll reports.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_REPORTS'], 'EXPORT') then
    raise exception 'You do not have EXPORT permission on Payroll reports.' using errcode = '42501';
  end if;
  if not mfin.fn_mfin_can_reveal_bank(v_org, 'EMPLOYEE') then
    raise exception 'Only an organization admin or a finance admin can see full account numbers.' using errcode = '42501';
  end if;
  if v_status not in ('processing', 'processed') then
    raise exception 'The bank sheet is only available for an approved run.' using errcode = '23514';
  end if;
  -- rate limit, counted from this user's own audit rows; the lock stops two parallel calls from both slipping under the limit
  perform pg_advisory_xact_lock(hashtextextended('bank_sheet:' || auth.uid()::text, 0));
  select count(*) into v_recent from wfo.wfo_payroll_download_log l where l.actor_auth_user_id = auth.uid() and l.kind = 'bank_sheet' and l.created_at > now() - interval '10 minutes';
  if v_recent >= 20 then
    raise exception 'Too many bank sheet downloads. Wait a few minutes and try again.' using errcode = '42501';
  end if;
  -- the audit row first: who, which run, when. It never holds an account number.
  insert into wfo.wfo_payroll_download_log (organization_id, kind, run_id, actor_auth_user_id) values (v_org, 'bank_sheet', p_run_id, auth.uid());
  select coalesce(jsonb_agg(jsonb_build_object('employee_number', e.employee_number, 'employee_name', btrim(e.first_name || ' ' || e.last_name),
           'bank_name', b.bank_name, 'branch', b.branch, 'ifsc', b.ifsc,
           'account_number', case when b.bank_account_id is null then null else mfin.fn_mfin_bank_decrypt(b.account_number_enc) end,
           'net_pay', p.net_pay, 'flag', case when b.bank_account_id is null then 'Missing bank account' end) order by e.employee_number), '[]'::jsonb) into v_rows
  from wfo.wfo_payslip p join wfo.wfo_employee e on e.employee_id = p.employee_id
  left join wfo.wfo_employee_bank_account b on b.employee_id = p.employee_id and b.status
  where p.run_id = p_run_id and p.organization_id = v_org;
  return jsonb_build_object('run_id', p_run_id, 'payroll_month', v_month, 'currency_code', v_currency, 'rows', v_rows);
end
$f$;

create function wfo.fn_payroll_report_pay_history(p_employee_id uuid default null) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_rows jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_REPORTS'], 'READ') then
    raise exception 'You do not have READ permission on Payroll reports.' using errcode = '42501';
  end if;
  if p_employee_id is not null and not exists (select 1 from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = v_org) then
    raise exception 'That employee is not in your active organization.' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('employee_number', e.employee_number, 'employee_name', btrim(e.first_name || ' ' || e.last_name), 'compensation_type', c.compensation_type,
           'amount', c.amount, 'currency_code', c.currency_code, 'effective_from', c.effective_from, 'effective_to', c.effective_to, 'is_active', c.status, 'change_reason', c.change_reason,
           'changed_at', c.updated_at,
           'changed_by', (select btrim(u.first_name || ' ' || u.last_name) from wfo.wfo_employee u where u.auth_user_id = coalesce(c.updated_by_auth_user_id, c.created_by_auth_user_id) and u.organization_id = v_org limit 1))
         order by e.employee_number, c.compensation_type, c.effective_from desc), '[]'::jsonb) into v_rows
  from (select * from wfo.wfo_employee_compensation x where x.organization_id = v_org and (p_employee_id is null or x.employee_id = p_employee_id) order by x.effective_from desc limit 5000) c
  join wfo.wfo_employee e on e.employee_id = c.employee_id;
  return jsonb_build_object('organization_id', v_org, 'rows', v_rows);
end
$f$;

create function wfo.fn_payroll_report_deduction_summary(p_run_id uuid) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org bigint;
  v_month date;
  v_status text;
  v_currency text;
  v_created timestamptz;
  v_rows jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select r.organization_id, coalesce(r.payroll_month, r.period_start), r.status, r.currency_code, r.created_at into v_org, v_month, v_status, v_currency, v_created
  from wfo.wfo_payroll_run r where r.run_id = p_run_id;
  if not found then
    raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That run is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_REPORTS'], 'READ') then
    raise exception 'You do not have READ permission on Payroll reports.' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('deduction_type', x.t, 'label', x.lbl, 'borne_by', x.b, 'is_statutory', x.s, 'statutory_code', x.c, 'employees', x.n, 'total', x.amt)
         order by x.s desc, x.t, x.b), '[]'::jsonb) into v_rows
  from (select d.deduction_type as t, min(d.component_label) as lbl, d.borne_by as b, d.is_statutory as s, d.statutory_code as c, count(distinct p.employee_id) as n, sum(d.amount) as amt
        from wfo.wfo_payslip_deduction d join wfo.wfo_payslip p on p.payslip_id = d.payslip_id
        where p.run_id = p_run_id and p.organization_id = v_org
        group by d.deduction_type, d.borne_by, d.is_statutory, d.statutory_code) x;
  return jsonb_build_object('run_id', p_run_id, 'currency_code', v_currency, 'rows', v_rows);
end
$f$;

create function wfo.fn_payroll_report_department_cost(p_run_id uuid) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org bigint;
  v_month date;
  v_status text;
  v_currency text;
  v_created timestamptz;
  v_depts jsonb;
  v_people jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select r.organization_id, coalesce(r.payroll_month, r.period_start), r.status, r.currency_code, r.created_at into v_org, v_month, v_status, v_currency, v_created
  from wfo.wfo_payroll_run r where r.run_id = p_run_id;
  if not found then
    raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That run is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_REPORTS'], 'READ') then
    raise exception 'You do not have READ permission on Payroll reports.' using errcode = '42501';
  end if;
  with s as (
    select e.employee_number, coalesce(dep.department_name, 'No department') as department_name, dep.department_id, p.gross_pay, p.total_deductions, p.net_pay,
           coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.borne_by = 'employer'), 0) as employer_cost
    from wfo.wfo_payslip p join wfo.wfo_employee e on e.employee_id = p.employee_id
    left join wfo.wfo_department dep on dep.department_id = e.department_id and dep.organization_id = v_org
    where p.run_id = p_run_id and p.organization_id = v_org
  )
  select
    (select coalesce(jsonb_agg(jsonb_build_object('department_id', x.department_id, 'department_name', x.department_name, 'employees', x.n, 'gross', x.gross, 'deductions', x.ded, 'net', x.net,
              'employer_cost', x.employer, 'percent_of_gross', case when x.total_gross = 0 then 0 else round(x.gross / x.total_gross * 100, 1) end) order by x.gross desc, x.department_name), '[]'::jsonb)
     from (select t.department_id, t.department_name, count(*) as n, coalesce(sum(t.gross_pay), 0) as gross, coalesce(sum(t.total_deductions), 0) as ded, coalesce(sum(t.net_pay), 0) as net,
                  sum(t.employer_cost) as employer, sum(coalesce(sum(t.gross_pay), 0)) over () as total_gross
           from s t group by t.department_id, t.department_name) x),
    (select coalesce(jsonb_agg(jsonb_build_object('employee_number', t.employee_number, 'department_name', t.department_name) order by t.employee_number), '[]'::jsonb) from s t)
  into v_depts, v_people;
  return jsonb_build_object('run_id', p_run_id, 'currency_code', v_currency, 'departments', v_depts, 'people', v_people);
end
$f$;

revoke all on function wfo.fn_payroll_report_runs(bigint) from public, anon;
grant execute on function wfo.fn_payroll_report_runs(bigint) to authenticated;
revoke all on function wfo.fn_payroll_report_variance(uuid, numeric) from public, anon;
grant execute on function wfo.fn_payroll_report_variance(uuid, numeric) to authenticated;
revoke all on function wfo.fn_payroll_report_payslip_status(uuid) from public, anon;
grant execute on function wfo.fn_payroll_report_payslip_status(uuid) to authenticated;
revoke all on function wfo.fn_payroll_report_run_audit(uuid) from public, anon;
grant execute on function wfo.fn_payroll_report_run_audit(uuid) to authenticated;
revoke all on function wfo.fn_payroll_bank_sheet(uuid) from public, anon;
grant execute on function wfo.fn_payroll_bank_sheet(uuid) to authenticated;
revoke all on function wfo.fn_payroll_report_pay_history(uuid) from public, anon;
grant execute on function wfo.fn_payroll_report_pay_history(uuid) to authenticated;
revoke all on function wfo.fn_payroll_report_deduction_summary(uuid) from public, anon;
grant execute on function wfo.fn_payroll_report_deduction_summary(uuid) to authenticated;
revoke all on function wfo.fn_payroll_report_department_cost(uuid) from public, anon;
grant execute on function wfo.fn_payroll_report_department_cost(uuid) to authenticated;

do $postcheck$
declare v_f text; v_def text;
begin
  foreach v_f in array array['wfo.fn_payroll_report_runs(bigint)', 'wfo.fn_payroll_report_variance(uuid,numeric)', 'wfo.fn_payroll_report_payslip_status(uuid)', 'wfo.fn_payroll_report_run_audit(uuid)', 'wfo.fn_payroll_bank_sheet(uuid)', 'wfo.fn_payroll_report_pay_history(uuid)', 'wfo.fn_payroll_report_deduction_summary(uuid)', 'wfo.fn_payroll_report_department_cost(uuid)'] loop
    if to_regprocedure(v_f) is null then raise exception 'PAYROLL_REPORTS_DRIFT: % was not created. Rolling back.', v_f; end if;
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_f)) or has_function_privilege('anon', to_regprocedure(v_f), 'execute')
       or has_function_privilege('public', to_regprocedure(v_f), 'execute') or not has_function_privilege('authenticated', to_regprocedure(v_f), 'execute') then
      raise exception 'PAYROLL_REPORTS_DRIFT: security definer or execute grants on % are wrong. Rolling back.', v_f;
    end if;
    if (select proconfig from pg_proc where oid = to_regprocedure(v_f)) is null then raise exception 'PAYROLL_REPORTS_DRIFT: % has no fixed search_path. Rolling back.', v_f; end if;
  end loop;
  select pg_get_constraintdef(c.oid) into v_def from pg_constraint c where c.conrelid = 'wfo.wfo_payroll_download_log'::regclass and c.conname = 'wfo_payroll_download_log_kind_check';
  if position('bank_sheet' in coalesce(v_def, '')) = 0 or position('register_csv' in v_def) = 0 or position('payslip_pdf' in v_def) = 0 then
    raise exception 'PAYROLL_REPORTS_DRIFT: the download-log kind check was not replaced as specified. Rolling back.';
  end if;
  v_def := pg_get_functiondef('wfo.fn_payroll_bank_sheet(uuid)'::regprocedure);
  if position('fn_mfin_can_reveal_bank' in v_def) = 0 or position('''DOWNLOAD''' in v_def) = 0 or position('''EXPORT''' in v_def) = 0 or position('''bank_sheet''' in v_def) = 0 then
    raise exception 'PAYROLL_REPORTS_DRIFT: the bank sheet function is missing a required guard. Rolling back.';
  end if;
  if has_table_privilege('authenticated', 'wfo.wfo_payroll_download_log', 'select') or has_table_privilege('authenticated', 'wfo.wfo_payroll_download_log', 'insert') then
    raise exception 'PAYROLL_REPORTS_DRIFT: authenticated can reach the download log directly. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102190000', 'payroll_reports');

commit;
