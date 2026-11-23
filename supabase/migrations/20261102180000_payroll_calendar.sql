-- PROPOSED -- NOT APPLIED. Payroll build, file 36: the pay calendar (S4). One saved calendar per organization, and the next periods computed from it.
-- Records itself in supabase_migrations.schema_migrations as 20261102180000 (name payroll_calendar). Apply BEFORE the app deploy. Apply file 39 (cascade) after this and 38.
--
-- WHAT IT ADDS
--   wfo.wfo_payroll_calendar                  one row per organization (unique): pay_frequency 'monthly', period_rule 'calendar_month', cutoff_day 1..28 (null = none), pay_date_rule
--                                             fixed_day | last_day | last_working_day, pay_day 1..28 (required for fixed_day, null otherwise), reminder_days 0..30 (null = none), status, audit columns.
--                                             RLS keyed to MFIN_PAYROLL_SETUP (select READ, insert CREATE, update UPDATE), no delete policy, and NO direct write grant: the function is the only write path.
--   wfo.fn_wfo_save_payroll_calendar(p_organization_id bigint, p_payload jsonb) -> jsonb       CREATE when none is saved, UPDATE otherwise. Returns the saved row.
--   wfo.fn_payroll_setup_summary(p_organization_id bigint) -> jsonb       READ on MFIN_PAYROLL_SETUP. What the read-only Setup sections show: the pay component configuration rows, the active PAYROLL payslip template (name, header
--                                             text, address lines, footer), the number of active employees and the saved calendar. ADDED to this file (the plan said two functions) because the
--                                             platform rule forbids an MFIN screen reading wfo tables or mfin.invoice_template directly: it must go through a definer function that checks the caller's MFIN privilege.
--                                             Nothing secret: configuration and template text only, no personal data.
--   wfo.fn_wfo_payroll_calendar_periods(p_organization_id bigint, p_from date, p_count integer) -> table(period_start, period_end, cutoff_date, pay_date)
--                                             the next p_count calendar months from the month of p_from (1 to 24). ZERO ROWS when no calendar has been saved: the screens then say so and fall back to the
--                                             calendar-month rule themselves. Accepts READ on MFIN_PAYROLL_SETUP or MFIN_PAYROLL_HOME, so Payroll home can use it.
--
-- WHAT THE PAY DATE IS (and is not): payroll still runs by calendar month (fn_wfo_generate_payroll_run takes the first of a month). Neither the cut-off day nor the pay date changes how a run is generated or what a
-- payslip prints. They are shown on Setup and Payroll home and nowhere else.
-- LAST WORKING DAY = the last Monday to Friday of the month. THERE IS NO HOLIDAY CALENDAR in the database, so a public holiday on that day is NOT skipped; the Setup screen says so in its help text.
--
-- Errors: 28000 (no usable session or password change required), 42501 (another organization, or no MFIN_PAYROLL_SETUP privilege), 23514 (invalid input, with a message a screen can show).

begin;

do $preflight$
declare v_missing text[] := '{}'; v_t text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102180000') then
    raise exception 'PAYROLL_CALENDAR_DRIFT: ledger row 20261102180000 already exists; this file is already applied. Nothing was changed.';
  end if;
  foreach v_t in array array['admin.organization', 'wfo.wfo_employee', 'wfo.wfo_payroll_component_config', 'mfin.invoice_template'] loop
    if to_regclass(v_t) is null then v_missing := array_append(v_missing, v_t); end if;
  end loop;
  if cardinality(v_missing) > 0 then
    raise exception 'PAYROLL_CALENDAR_DRIFT: missing objects: %. Nothing was changed.', array_to_string(v_missing, ', ');
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception 'PAYROLL_CALENDAR_DRIFT: an admin helper is missing. Nothing was changed.';
  end if;
  if to_regclass('wfo.wfo_payroll_calendar') is not null then
    raise exception 'PAYROLL_CALENDAR_DRIFT: wfo.wfo_payroll_calendar already exists. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_wfo_save_payroll_calendar(bigint,jsonb)') is not null or to_regprocedure('wfo.fn_wfo_payroll_calendar_periods(bigint,date,integer)') is not null
     or to_regprocedure('wfo.fn_payroll_setup_summary(bigint)') is not null then
    raise exception 'PAYROLL_CALENDAR_DRIFT: a calendar function already exists. Nothing was changed.';
  end if;
end $preflight$;

create table wfo.wfo_payroll_calendar (
  calendar_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null unique references admin.organization (organization_id),
  pay_frequency text not null default 'monthly',
  period_rule text not null default 'calendar_month',
  cutoff_day smallint,
  pay_date_rule text not null,
  pay_day smallint,
  reminder_days smallint,
  status boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  updated_by_auth_user_id uuid,
  constraint wfo_payroll_calendar_frequency_check check (pay_frequency in ('monthly')),
  constraint wfo_payroll_calendar_period_rule_check check (period_rule in ('calendar_month')),
  constraint wfo_payroll_calendar_cutoff_check check (cutoff_day is null or cutoff_day between 1 and 28),
  constraint wfo_payroll_calendar_pay_rule_check check (pay_date_rule in ('fixed_day', 'last_day', 'last_working_day')),
  constraint wfo_payroll_calendar_pay_day_check check (pay_day is null or pay_day between 1 and 28),
  constraint wfo_payroll_calendar_pay_day_required check (pay_date_rule <> 'fixed_day' or pay_day is not null),
  constraint wfo_payroll_calendar_reminder_check check (reminder_days is null or reminder_days between 0 and 30)
);

alter table wfo.wfo_payroll_calendar enable row level security;
revoke all on table wfo.wfo_payroll_calendar from public, anon, authenticated;
grant select on wfo.wfo_payroll_calendar to authenticated;

create policy active_organization_only on wfo.wfo_payroll_calendar as restrictive for all to authenticated
  using ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())))
  with check ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())));
create policy must_change_password_guard on wfo.wfo_payroll_calendar as restrictive for all to authenticated
  using (((select admin.fn_session_must_change_password()) is not true)) with check (((select admin.fn_session_must_change_password()) is not true));
create policy wfo_payroll_calendar_select on wfo.wfo_payroll_calendar for select
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_PAYROLL_SETUP']::text[], 'READ'));
create policy wfo_payroll_calendar_insert on wfo.wfo_payroll_calendar for insert
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_PAYROLL_SETUP']::text[], 'CREATE'));
create policy wfo_payroll_calendar_update on wfo.wfo_payroll_calendar for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_PAYROLL_SETUP']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_PAYROLL_SETUP']::text[], 'UPDATE'));

-- ── save ────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
create function wfo.fn_wfo_save_payroll_calendar(p_organization_id bigint, p_payload jsonb) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_exists   boolean;
  v_rule     text;
  v_pay_day  smallint;
  v_cutoff   smallint;
  v_reminder smallint;
  v_row      wfo.wfo_payroll_calendar;
  -- one integer from the payload: null when absent or empty, an error when it is not a whole number
  v_txt      text;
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
  perform pg_advisory_xact_lock(hashtextextended('payroll_calendar:' || p_organization_id::text, 0));
  select exists (select 1 from wfo.wfo_payroll_calendar c where c.organization_id = p_organization_id) into v_exists;
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_SETUP'], case when v_exists then 'UPDATE' else 'CREATE' end) then
    raise exception 'You do not have % permission on Payroll setup.', case when v_exists then 'UPDATE' else 'CREATE' end using errcode = '42501';
  end if;

  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'Pay calendar details are required.' using errcode = '23514';
  end if;
  v_rule := lower(btrim(coalesce(p_payload ->> 'pay_date_rule', '')));
  if v_rule not in ('fixed_day', 'last_day', 'last_working_day') then
    raise exception 'Choose how the pay date is set: a fixed day, the last day of the month, or the last working day.' using errcode = '23514';
  end if;

  v_txt := nullif(btrim(coalesce(p_payload ->> 'pay_day', '')), '');
  if v_txt is not null and v_txt !~ '^[0-9]{1,2}$' then raise exception 'Enter the pay day as a whole number from 1 to 28.' using errcode = '23514'; end if;
  v_pay_day := case when v_rule = 'fixed_day' then v_txt::smallint else null end;
  if v_rule = 'fixed_day' and (v_pay_day is null or v_pay_day not between 1 and 28) then
    raise exception 'Enter a pay day from 1 to 28 for a fixed pay day.' using errcode = '23514';
  end if;

  v_txt := nullif(btrim(coalesce(p_payload ->> 'cutoff_day', '')), '');
  if v_txt is not null and v_txt !~ '^[0-9]{1,2}$' then raise exception 'Enter the cut-off day as a whole number from 1 to 28, or leave it empty.' using errcode = '23514'; end if;
  v_cutoff := v_txt::smallint;
  if v_cutoff is not null and v_cutoff not between 1 and 28 then raise exception 'The cut-off day must be from 1 to 28, or empty.' using errcode = '23514'; end if;

  v_txt := nullif(btrim(coalesce(p_payload ->> 'reminder_days', '')), '');
  if v_txt is not null and v_txt !~ '^[0-9]{1,2}$' then raise exception 'Enter the reminder days as a whole number from 0 to 30, or leave it empty.' using errcode = '23514'; end if;
  v_reminder := v_txt::smallint;
  if v_reminder is not null and v_reminder not between 0 and 30 then raise exception 'The reminder days must be from 0 to 30, or empty.' using errcode = '23514'; end if;

  if v_exists then
    update wfo.wfo_payroll_calendar set pay_date_rule = v_rule, pay_day = v_pay_day, cutoff_day = v_cutoff, reminder_days = v_reminder, status = true,
           updated_at = now(), updated_by_auth_user_id = auth.uid()
    where organization_id = p_organization_id
    returning * into v_row;
  else
    insert into wfo.wfo_payroll_calendar (organization_id, pay_date_rule, pay_day, cutoff_day, reminder_days, created_by_auth_user_id, updated_by_auth_user_id)
    values (p_organization_id, v_rule, v_pay_day, v_cutoff, v_reminder, auth.uid(), auth.uid())
    returning * into v_row;
  end if;

  return jsonb_build_object('calendar_id', v_row.calendar_id, 'organization_id', v_row.organization_id, 'pay_frequency', v_row.pay_frequency, 'period_rule', v_row.period_rule,
    'cutoff_day', v_row.cutoff_day, 'pay_date_rule', v_row.pay_date_rule, 'pay_day', v_row.pay_day, 'reminder_days', v_row.reminder_days, 'updated_at', v_row.updated_at);
end
$f$;

-- ── the read-only Setup sections ───────────────────────────────────────────────────────────────────────────────────────────────────────────────────
create function wfo.fn_payroll_setup_summary(p_organization_id bigint) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_components jsonb;
  v_template   jsonb;
  v_people     integer;
  v_calendar   jsonb;
  v_currency   text;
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

  select coalesce(jsonb_agg(jsonb_build_object(
           'component_category', c.component_category, 'component_type', c.component_type, 'component_label', c.component_label, 'calculation_method', c.calculation_method,
           'percentage', c.percentage, 'fixed_amount', c.fixed_amount, 'borne_by', c.borne_by, 'is_statutory', c.is_statutory, 'statutory_code', c.statutory_code,
           'is_active', c.is_active, 'effective_from', c.effective_from, 'effective_to', c.effective_to)
         order by (c.component_category <> 'earning'), c.display_order nulls last, c.component_label), '[]'::jsonb) into v_components
  from wfo.wfo_payroll_component_config c where c.organization_id = p_organization_id and c.legal_entity_id is null;

  -- the template the payslip would use: the default ACTIVE PAYROLL template of the organization (none = the basic payslip)
  select jsonb_build_object('template_id', t.id, 'template_name', t.template_name, 'issuer_display_name', t.issuer_display_name,
                            'issuer_address_lines', coalesce(to_jsonb(t.issuer_address_lines), '[]'::jsonb), 'footer_text', t.footer_text, 'has_own_logo', t.logo_path is not null) into v_template
  from mfin.invoice_template t where t.organization_id = p_organization_id and t.template_type = 'PAYROLL' and t.status = 'ACTIVE'
  order by t.is_default desc, t.template_name limit 1;

  select nullif(btrim(o.currency_code), '') into v_currency from admin.organization o where o.organization_id = p_organization_id;
  select count(*) into v_people from wfo.wfo_employee e where e.organization_id = p_organization_id and e.employment_status = 'active';

  select to_jsonb(x) into v_calendar from (select c.pay_frequency, c.period_rule, c.cutoff_day, c.pay_date_rule, c.pay_day, c.reminder_days, c.updated_at
                                           from wfo.wfo_payroll_calendar c where c.organization_id = p_organization_id and c.status) x;

  return jsonb_build_object('organization_id', p_organization_id, 'currency_code', v_currency, 'components', v_components, 'template', v_template, 'active_employees', v_people, 'calendar', v_calendar);
end
$f$;

-- ── the next periods ──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
create function wfo.fn_wfo_payroll_calendar_periods(p_organization_id bigint, p_from date, p_count integer) returns table (period_start date, period_end date, cutoff_date date, pay_date date)
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_cal wfo.wfo_payroll_calendar;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_SETUP', 'MFIN_PAYROLL_HOME'], 'READ') then
    raise exception 'You do not have READ permission on Payroll.' using errcode = '42501';
  end if;
  if p_from is null or p_count is null or p_count < 1 or p_count > 24 then
    raise exception 'Give a start date and a number of periods from 1 to 24.' using errcode = '23514';
  end if;

  select * into v_cal from wfo.wfo_payroll_calendar c where c.organization_id = p_organization_id and c.status;
  if not found then return; end if;     -- no calendar saved: no rows, the screens say so

  return query
  select m.d::date,
         (m.d + interval '1 month - 1 day')::date,
         case when v_cal.cutoff_day is null then null else (m.d + (v_cal.cutoff_day - 1) * interval '1 day')::date end,
         case v_cal.pay_date_rule
           when 'fixed_day' then (m.d + (v_cal.pay_day - 1) * interval '1 day')::date
           when 'last_day' then (m.d + interval '1 month - 1 day')::date
           else ((m.d + interval '1 month - 1 day')::date - (case extract(isodow from (m.d + interval '1 month - 1 day')::date)::int when 6 then 1 when 7 then 2 else 0 end))::date
         end
  from generate_series(date_trunc('month', p_from)::date, (date_trunc('month', p_from)::date + (p_count - 1) * interval '1 month')::date, interval '1 month') as m(d)   -- timestamp series: no time zone can move a month
  order by m.d;
end
$f$;

revoke all on function wfo.fn_wfo_save_payroll_calendar(bigint, jsonb) from public, anon;
grant execute on function wfo.fn_wfo_save_payroll_calendar(bigint, jsonb) to authenticated;
revoke all on function wfo.fn_payroll_setup_summary(bigint) from public, anon;
grant execute on function wfo.fn_payroll_setup_summary(bigint) to authenticated;
revoke all on function wfo.fn_wfo_payroll_calendar_periods(bigint, date, integer) from public, anon;
grant execute on function wfo.fn_wfo_payroll_calendar_periods(bigint, date, integer) to authenticated;

do $postcheck$
declare v_f text;
begin
  if not (select relrowsecurity from pg_class where oid = 'wfo.wfo_payroll_calendar'::regclass) then
    raise exception 'PAYROLL_CALENDAR_POSTCHECK: row level security is not on. Rolling back.';
  end if;
  if has_table_privilege('authenticated', 'wfo.wfo_payroll_calendar', 'insert') or has_table_privilege('authenticated', 'wfo.wfo_payroll_calendar', 'update')
     or has_table_privilege('authenticated', 'wfo.wfo_payroll_calendar', 'delete') or has_any_column_privilege('authenticated', 'wfo.wfo_payroll_calendar', 'insert,update')
     or has_table_privilege('anon', 'wfo.wfo_payroll_calendar', 'select') then
    raise exception 'PAYROLL_CALENDAR_POSTCHECK: authenticated can write the table directly, or anon can read it. Rolling back.';
  end if;
  if (select count(*) from pg_policies where schemaname = 'wfo' and tablename = 'wfo_payroll_calendar') <> 5
     or exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_payroll_calendar' and cmd = 'DELETE') then
    raise exception 'PAYROLL_CALENDAR_POSTCHECK: expected 5 policies and no delete policy. Rolling back.';
  end if;
  foreach v_f in array array['wfo.fn_wfo_save_payroll_calendar(bigint,jsonb)', 'wfo.fn_wfo_payroll_calendar_periods(bigint,date,integer)', 'wfo.fn_payroll_setup_summary(bigint)'] loop
    if to_regprocedure(v_f) is null then raise exception 'PAYROLL_CALENDAR_POSTCHECK: % was not created. Rolling back.', v_f; end if;
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_f)) or has_function_privilege('anon', to_regprocedure(v_f), 'execute')
       or has_function_privilege('public', to_regprocedure(v_f), 'execute') or not has_function_privilege('authenticated', to_regprocedure(v_f), 'execute') then
      raise exception 'PAYROLL_CALENDAR_POSTCHECK: security definer or execute grants on % are wrong. Rolling back.', v_f;
    end if;
  end loop;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102180000', 'payroll_calendar');

commit;
