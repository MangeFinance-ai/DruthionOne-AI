-- PROPOSED -- NOT APPLIED. Payroll > Setup: "Mark as complete" per step (owner walkthrough, 13 Nov 2026, section 1).
-- Records itself in supabase_migrations.schema_migrations as 20261113100000 (name payroll_setup_steps). Apply BEFORE the app deploy that shows the button.
--
-- WHAT IT ADDS
--   wfo.wfo_payroll_setup_step     one row per organization and COMPLETED step: organization_id, step_code (one of the ten below), completed_at, completed_by_auth_user_id.
--                                  No row = not complete. RLS on, and NO grant to authenticated or anon at all: the two functions below are the only way in.
--   wfo.fn_wfo_payroll_setup_steps(p_organization_id bigint) -> jsonb
--                                  READ on MFIN_PAYROLL_SETUP. The ten steps in order: [{step_code, position, completed_at}], completed_at null when not complete.
--   wfo.fn_wfo_set_payroll_setup_step(p_organization_id bigint, p_step_code text, p_complete boolean) -> jsonb
--                                  UPDATE on MFIN_PAYROLL_SETUP. Returns the same list as above, after the change.
--                                  Complete: every EARLIER step must already be complete (the owner: "block the next step until the previous one is marked complete").
--                                  Completing a step that is already complete changes nothing.
--                                  Reopen (p_complete false): reopens that step AND every later step, so the completed steps are always the first N, never a gap.
--
-- THE TEN STEPS, in order (the same as the Setup screen's sections):
--   company_logo, payslip_template, pay_components, pay_calendar, pay_groups, statutory_registrations, tax_rules, salary_bank_account, approvals_roles, ledger_accounts
--
-- What "complete" means: the payroll person says the step is done. It does not check the step's data and does not change how payroll runs. No grant is changed.
--
-- Errors: 28000 (no usable session or password change required), 42501 (another organization, or no MFIN_PAYROLL_SETUP privilege), 23514 (unknown step,
-- or an earlier step is not complete, with a message a screen can show).

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261113100000') then
    raise exception 'PAYROLL_SETUP_STEPS_DRIFT: ledger row 20261113100000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if to_regclass('admin.organization') is null then
    raise exception 'PAYROLL_SETUP_STEPS_DRIFT: admin.organization is missing. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception 'PAYROLL_SETUP_STEPS_DRIFT: an admin helper is missing. Nothing was changed.';
  end if;
  if to_regclass('wfo.wfo_payroll_setup_step') is not null then
    raise exception 'PAYROLL_SETUP_STEPS_DRIFT: wfo.wfo_payroll_setup_step already exists. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_wfo_payroll_setup_steps(bigint)') is not null or to_regprocedure('wfo.fn_wfo_set_payroll_setup_step(bigint,text,boolean)') is not null
     or to_regprocedure('wfo.fn_payroll_setup_step_codes()') is not null then
    raise exception 'PAYROLL_SETUP_STEPS_DRIFT: a setup step function already exists. Nothing was changed.';
  end if;
end $preflight$;

create table wfo.wfo_payroll_setup_step (
  organization_id bigint not null references admin.organization (organization_id),
  step_code text not null,
  completed_at timestamptz not null default now(),
  completed_by_auth_user_id uuid,
  primary key (organization_id, step_code),
  constraint wfo_payroll_setup_step_code_check check (step_code in ('company_logo', 'payslip_template', 'pay_components', 'pay_calendar', 'pay_groups',
    'statutory_registrations', 'tax_rules', 'salary_bank_account', 'approvals_roles', 'ledger_accounts'))
);

alter table wfo.wfo_payroll_setup_step enable row level security;
revoke all on table wfo.wfo_payroll_setup_step from public, anon, authenticated;

-- The order of the steps, and the name each has on the Setup screen (for messages). Internal: no execute grant.
create function wfo.fn_payroll_setup_step_codes() returns table (step_code text, step_position integer, title text)
language sql immutable set search_path to 'wfo', 'pg_temp' as $f$
  select s.code, s.pos::integer, s.title
  from unnest(
    array['company_logo', 'payslip_template', 'pay_components', 'pay_calendar', 'pay_groups', 'statutory_registrations', 'tax_rules', 'salary_bank_account', 'approvals_roles', 'ledger_accounts'],
    array['Company and logo', 'Payslip template', 'Pay components', 'Pay calendar', 'Pay groups', 'Statutory registrations', 'Tax rules', 'Salary bank account', 'Approvals and roles', 'Ledger accounts']
  ) with ordinality as s(code, title, pos)
$f$;
revoke all on function wfo.fn_payroll_setup_step_codes() from public, anon, authenticated;

-- ── read ────────────────────────────────────────────────────────────────────────────────────────────────────────────────
create function wfo.fn_wfo_payroll_setup_steps(p_organization_id bigint) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_SETUP'], 'READ') then
    raise exception 'You do not have READ permission on Payroll setup.' using errcode = '42501';
  end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object('step_code', c.step_code, 'position', c.step_position, 'completed_at', s.completed_at) order by c.step_position), '[]'::jsonb)
    from wfo.fn_payroll_setup_step_codes() c
    left join wfo.wfo_payroll_setup_step s on s.organization_id = p_organization_id and s.step_code = c.step_code
  );
end
$f$;

-- ── mark complete / reopen ─────────────────────────────────────────────────────────────────────────────────────────────────
create function wfo.fn_wfo_set_payroll_setup_step(p_organization_id bigint, p_step_code text, p_complete boolean) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_pos integer;
  v_first_open text;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_SETUP'], 'UPDATE') then
    raise exception 'You do not have UPDATE permission on Payroll setup.' using errcode = '42501';
  end if;
  select c.step_position into v_pos from wfo.fn_payroll_setup_step_codes() c where c.step_code = p_step_code;
  if v_pos is null then
    raise exception 'There is no setup step called %.', coalesce(p_step_code, '(none)') using errcode = '23514';
  end if;
  if p_complete is null then
    raise exception 'Say whether the step is complete.' using errcode = '23514';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('payroll_setup_step:' || p_organization_id::text, 0));

  if p_complete then
    select c.title into v_first_open
    from wfo.fn_payroll_setup_step_codes() c
    where c.step_position < v_pos
      and not exists (select 1 from wfo.wfo_payroll_setup_step s where s.organization_id = p_organization_id and s.step_code = c.step_code)
    order by c.step_position limit 1;
    if v_first_open is not null then
      raise exception 'Mark "%" as complete first. Steps are completed in order.', v_first_open using errcode = '23514';
    end if;
    insert into wfo.wfo_payroll_setup_step (organization_id, step_code, completed_by_auth_user_id)
    values (p_organization_id, p_step_code, auth.uid())
    on conflict (organization_id, step_code) do nothing;
  else
    delete from wfo.wfo_payroll_setup_step s
    using wfo.fn_payroll_setup_step_codes() c
    where s.organization_id = p_organization_id and s.step_code = c.step_code and c.step_position >= v_pos;
  end if;

  return wfo.fn_wfo_payroll_setup_steps(p_organization_id);
end
$f$;

revoke all on function wfo.fn_wfo_payroll_setup_steps(bigint) from public, anon;
grant execute on function wfo.fn_wfo_payroll_setup_steps(bigint) to authenticated;
revoke all on function wfo.fn_wfo_set_payroll_setup_step(bigint, text, boolean) from public, anon;
grant execute on function wfo.fn_wfo_set_payroll_setup_step(bigint, text, boolean) to authenticated;

do $postcheck$
declare v_f text;
begin
  if not (select relrowsecurity from pg_class where oid = 'wfo.wfo_payroll_setup_step'::regclass) then
    raise exception 'PAYROLL_SETUP_STEPS_POSTCHECK: row level security is not on. Rolling back.';
  end if;
  if has_table_privilege('authenticated', 'wfo.wfo_payroll_setup_step', 'select') or has_table_privilege('authenticated', 'wfo.wfo_payroll_setup_step', 'insert')
     or has_table_privilege('authenticated', 'wfo.wfo_payroll_setup_step', 'update') or has_table_privilege('authenticated', 'wfo.wfo_payroll_setup_step', 'delete')
     or has_table_privilege('anon', 'wfo.wfo_payroll_setup_step', 'select') then
    raise exception 'PAYROLL_SETUP_STEPS_POSTCHECK: the table can be read or written directly. Rolling back.';
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_payroll_setup_step_codes()', 'execute') then
    raise exception 'PAYROLL_SETUP_STEPS_POSTCHECK: the internal step list is callable by authenticated. Rolling back.';
  end if;
  foreach v_f in array array['wfo.fn_wfo_payroll_setup_steps(bigint)', 'wfo.fn_wfo_set_payroll_setup_step(bigint,text,boolean)'] loop
    if to_regprocedure(v_f) is null then raise exception 'PAYROLL_SETUP_STEPS_POSTCHECK: % was not created. Rolling back.', v_f; end if;
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_f)) or has_function_privilege('anon', to_regprocedure(v_f), 'execute')
       or has_function_privilege('public', to_regprocedure(v_f), 'execute') or not has_function_privilege('authenticated', to_regprocedure(v_f), 'execute') then
      raise exception 'PAYROLL_SETUP_STEPS_POSTCHECK: security definer or execute grants on % are wrong. Rolling back.', v_f;
    end if;
  end loop;
  if (select count(*) from wfo.fn_payroll_setup_step_codes()) <> 10 then
    raise exception 'PAYROLL_SETUP_STEPS_POSTCHECK: expected ten steps. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261113100000', 'payroll_setup_steps');

commit;
