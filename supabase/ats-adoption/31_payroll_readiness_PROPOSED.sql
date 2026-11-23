-- PROPOSED -- NOT APPLIED. Payroll build, file 31: wfo.fn_payroll_readiness, the ONLY way a ManageFinance user learns anything about Workforce pay data.
-- Records itself in supabase_migrations.schema_migrations as 20261102130000 (name payroll_readiness). Needs file 27 (the bank-account and tax-profile tables) applied.
--
-- WHY IT EXISTS: a role holds screens of its own application only (admin.fn_is_valid_role_interface), so an MFIN user can never read the Workforce tables. Run payroll must still say who is
-- ready to be paid and who will be skipped. This SECURITY DEFINER function checks the caller's MFIN privilege and returns yes/no flags and a pay total, never a secret:
-- NO account number, NO PAN, NOT EVEN THE LAST 4 DIGITS, no bank name, no regime. It requires NO Workforce privilege (it must work for a user who holds none).
--
-- GATE: READ on any of MFIN_PAYROLL_HOME, MFIN_PAYROLL_RUN, MFIN_MONTHLY_PAYROLL (any-of; a code that does not exist yet simply does not match) in the caller's active organization.
-- RETURNS jsonb (so an organization with no employees still carries its currency and run):
--   { organization_id, payroll_month, currency_code (from admin.organization; the screen never defaults to INR),
--     existing_run: null | { run_id, status } (the month's non-cancelled run, at most one),
--     people: [ { employee_id, employee_number, display_name, has_pay, gross_monthly, has_bank, has_tax, ready, will_be_in_run, issues[] } ... ] }
--   one person per ACTIVE employee. has_pay: some pay row overlapping the month with an amount above 0. will_be_in_run = has_pay, matching fn_wfo_generate_payroll_run, which skips a person
--   with no pay row in the month. gross_monthly: the latest-starting pay row per component overlapping the month, summed (what the generator would use). ready = pay, bank account and tax profile.
--   issues: "No pay set", "No bank account", "No tax profile". Missing bank or tax are warnings for the screen, not blockers.
--
-- Errors: 28000 (no session or password change required), 42501 (another organization, or no MFIN privilege), 23514 (the month is not the first day of a month).

begin;

do $preflight$
declare v_missing text[] := '{}'; v_t text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102130000') then
    raise exception 'PAYROLL_READINESS_DRIFT: ledger row 20261102130000 already exists; this file is already applied. Nothing was changed.';
  end if;
  foreach v_t in array array['wfo.wfo_employee', 'wfo.wfo_employee_compensation', 'wfo.wfo_employee_bank_account', 'wfo.wfo_employee_tax_profile', 'wfo.wfo_payroll_run', 'admin.organization'] loop
    if to_regclass(v_t) is null then v_missing := array_append(v_missing, v_t); end if;
  end loop;
  if cardinality(v_missing) > 0 then
    raise exception 'PAYROLL_READINESS_DRIFT: missing objects: % (apply file 27 first). Nothing was changed.', array_to_string(v_missing, ', ');
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception 'PAYROLL_READINESS_DRIFT: an admin helper is missing. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_payroll_readiness(bigint,date)') is not null then
    raise exception 'PAYROLL_READINESS_DRIFT: wfo.fn_payroll_readiness already exists. Nothing was changed.';
  end if;
end $preflight$;

create function wfo.fn_payroll_readiness(p_organization_id bigint, p_payroll_month date) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_currency text;
  v_start    date;
  v_end      date;
  v_run      jsonb;
  v_people   jsonb;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_HOME', 'MFIN_PAYROLL_RUN', 'MFIN_MONTHLY_PAYROLL'], 'READ') then
    raise exception 'You do not have READ permission on Payroll.' using errcode = '42501';
  end if;
  if p_payroll_month is null or date_trunc('month', p_payroll_month)::date <> p_payroll_month then
    raise exception 'The payroll month must be the first day of a calendar month.' using errcode = '23514';
  end if;
  v_start := p_payroll_month;
  v_end   := (p_payroll_month + interval '1 month - 1 day')::date;

  select coalesce(nullif(btrim(o.currency_code), ''), 'USD') into v_currency from admin.organization o where o.organization_id = p_organization_id;
  v_currency := coalesce(v_currency, 'USD');

  select jsonb_build_object('run_id', r.run_id, 'status', r.status) into v_run
  from wfo.wfo_payroll_run r where r.organization_id = p_organization_id and r.payroll_month = p_payroll_month and r.status <> 'cancelled'
  order by r.created_at desc limit 1;

  select coalesce(jsonb_agg(jsonb_build_object(
           'employee_id', x.employee_id, 'employee_number', x.employee_number, 'display_name', x.display_name,
           'has_pay', x.has_pay, 'gross_monthly', x.gross, 'has_bank', x.has_bank, 'has_tax', x.has_tax,
           'ready', (x.has_pay and x.has_bank and x.has_tax), 'will_be_in_run', x.has_pay,
           'issues', to_jsonb(array_remove(array[case when not x.has_pay then 'No pay set' end, case when not x.has_bank then 'No bank account' end, case when not x.has_tax then 'No tax profile' end], null))
         ) order by x.employee_number), '[]'::jsonb) into v_people
  from (
    select e.employee_id, e.employee_number, btrim(e.first_name || ' ' || e.last_name) as display_name,
           coalesce(pay.has_pay, false) as has_pay, coalesce(pay.gross, 0) as gross,
           exists (select 1 from wfo.wfo_employee_bank_account b where b.employee_id = e.employee_id and b.status) as has_bank,
           exists (select 1 from wfo.wfo_employee_tax_profile t where t.employee_id = e.employee_id and t.status) as has_tax
    from wfo.wfo_employee e
    left join lateral (
      select bool_or(l.amount > 0) as has_pay, sum(l.amount) as gross
      from (select distinct on (c.compensation_type) c.amount
            from wfo.wfo_employee_compensation c
            where c.employee_id = e.employee_id and c.organization_id = p_organization_id and c.status = true
              and c.effective_from <= v_end and (c.effective_to is null or c.effective_to >= v_start)
            order by c.compensation_type, c.effective_from desc) l
    ) pay on true
    where e.organization_id = p_organization_id and e.employment_status = 'active'
  ) x;

  return jsonb_build_object('organization_id', p_organization_id, 'payroll_month', p_payroll_month, 'currency_code', v_currency, 'existing_run', v_run, 'people', v_people);
end
$f$;
revoke all on function wfo.fn_payroll_readiness(bigint, date) from public, anon;
grant execute on function wfo.fn_payroll_readiness(bigint, date) to authenticated;

do $postcheck$
begin
  if to_regprocedure('wfo.fn_payroll_readiness(bigint,date)') is null then raise exception 'PAYROLL_READINESS_DRIFT: postcheck failed, the function was not created. Rolling back.'; end if;
  if not (select prosecdef from pg_proc where oid = 'wfo.fn_payroll_readiness(bigint,date)'::regprocedure)
     or has_function_privilege('anon', 'wfo.fn_payroll_readiness(bigint,date)', 'execute') or has_function_privilege('public', 'wfo.fn_payroll_readiness(bigint,date)', 'execute')
     or not has_function_privilege('authenticated', 'wfo.fn_payroll_readiness(bigint,date)', 'execute') then
    raise exception 'PAYROLL_READINESS_DRIFT: postcheck failed, security definer or execute grants are wrong. Rolling back.';
  end if;
  if position('account_last4' in pg_get_functiondef('wfo.fn_payroll_readiness(bigint,date)'::regprocedure)) > 0 or position('_enc' in pg_get_functiondef('wfo.fn_payroll_readiness(bigint,date)'::regprocedure)) > 0
     or position('pan_last4' in pg_get_functiondef('wfo.fn_payroll_readiness(bigint,date)'::regprocedure)) > 0 then
    raise exception 'PAYROLL_READINESS_DRIFT: postcheck failed, the function mentions a secret or masked column. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102130000', 'payroll_readiness');

commit;
