-- PROPOSED -- NOT APPLIED. Payroll build, file 38: Taxes and statutory, a working TRACKER (S6): authorities, payments, filings, and what is owed derived live from approved runs.
-- Records itself in supabase_migrations.schema_migrations as 20261102200000 (name payroll_statutory). Apply BEFORE the app deploy. Apply file 39 (cascade) afterwards.
--
-- NOTHING ABOUT A RATE, SLAB, THRESHOLD OR DUE DATE IS IN THIS FILE. Authorities, which statutory codes belong to each, and the due-date rules are DATA the organization admin enters in the Rules tab
-- (the owner is collecting them from the accountant). Every table below is created EMPTY. Until a rule exists, an obligation shows status 'rule_missing'.
--
-- TABLES (RLS on; select needs READ on MFIN_PAYROLL_STATUTORY; authenticated has SELECT only, so the functions are the ONLY write path; audit columns; NO delete policy and no delete grant):
--   wfo.wfo_payroll_authority          name (unique per organization, case-insensitive), country_code, statutory_codes text[] (matched to wfo_payslip_deduction.statutory_code), payment_due_day 1..31 (capped to the month's
--                                      last day), payment_due_month_offset 0 = the pay month / 1 = the next month, return_frequency monthly|quarterly|annual|none, return_due_day, return_due_month_offset,
--                                      registration_label and registration_number (not secret), status (false = deactivated, never deleted).
--   wfo.wfo_payroll_statutory_payment  one row per payment (several per obligation allowed): run, authority, paid_on, amount > 0, reference_number, bank_account_note, status recorded|voided, void_reason.
--   wfo.wfo_payroll_statutory_filing   authority, period_start..period_end, filed_on, acknowledgement_number, status recorded|voided, void_reason.
-- FUNCTIONS (SECURITY DEFINER, fixed search_path, EXECUTE for authenticated only; each rechecks the session, the password-change flag, the active organization and the privilege; another organization = 42501):
--   wfo.fn_payroll_statutory_obligations(p_organization_id, p_due_soon_days int default 10)   READ. One row per APPROVED run (processing or processed; drafts and cancelled never count) and ACTIVE authority whose
--        mapped statutory_codes have deduction lines on that run. Employee-borne and employer-borne amounts are summed SEPARATELY. Status derived live on every call, nothing synced:
--        paid | rule_missing | overdue | due_soon | upcoming. Also the filing covering the month and every payment (voided ones are kept and shown, not counted).
--   wfo.fn_payroll_statutory_save_authority(p_organization_id, p_authority_id uuid, p_payload jsonb)   CREATE (id null) or UPDATE. A statutory code may belong to only one ACTIVE authority (23505).
--   wfo.fn_payroll_statutory_record_payment(p_organization_id, p_run_id, p_authority_id, p_payload)   UPDATE. Only for an approved run, else 23514 "Payments can only be recorded for an approved run".
--   wfo.fn_payroll_statutory_record_filing(p_organization_id, p_authority_id, p_payload)             UPDATE.
--   wfo.fn_payroll_statutory_void(p_organization_id, p_kind text, p_id uuid, p_reason text)           UPDATE. Reason trimmed and not empty; the row is KEPT, marked voided.
--   wfo.fn_payroll_statutory_payment_sheet(p_organization_id, p_authority_id, p_from date, p_to date) READ and EXPORT. One authority's obligations and payments, no personal data.
-- Errors: 28000, 42501, 23514 (invalid input, plain message), 23505 (duplicate name or code), P0002 (no such record).

begin;

do $preflight$
declare v_missing text[] := '{}'; v_t text; v_c text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102200000') then
    raise exception 'PAYROLL_STATUTORY_DRIFT: ledger row 20261102200000 already exists; this file is already applied. Nothing was changed.';
  end if;
  foreach v_t in array array['wfo.wfo_payroll_run', 'wfo.wfo_payslip', 'wfo.wfo_payslip_deduction', 'admin.organization'] loop
    if to_regclass(v_t) is null then v_missing := array_append(v_missing, v_t); end if;
  end loop;
  foreach v_c in array array['wfo_payslip_deduction.statutory_code', 'wfo_payslip_deduction.borne_by', 'wfo_payslip_deduction.amount', 'wfo_payslip_deduction.payslip_id',
                             'wfo_payslip.run_id', 'wfo_payroll_run.payroll_month', 'wfo_payroll_run.period_start', 'wfo_payroll_run.status', 'wfo_payroll_run.currency_code'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = split_part(v_c, '.', 1) and column_name = split_part(v_c, '.', 2)) then
      v_missing := array_append(v_missing, v_c);
    end if;
  end loop;
  if cardinality(v_missing) > 0 then
    raise exception 'PAYROLL_STATUTORY_DRIFT: missing objects: %. Nothing was changed.', array_to_string(v_missing, ', ');
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception 'PAYROLL_STATUTORY_DRIFT: an admin helper is missing. Nothing was changed.';
  end if;
  if to_regclass('wfo.wfo_payroll_authority') is not null or to_regclass('wfo.wfo_payroll_statutory_payment') is not null or to_regclass('wfo.wfo_payroll_statutory_filing') is not null then
    raise exception 'PAYROLL_STATUTORY_DRIFT: one of the statutory tables already exists. Nothing was changed.';
  end if;
  if exists (select 1 from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname like 'fn_payroll_statutory_%') then
    raise exception 'PAYROLL_STATUTORY_DRIFT: a statutory function already exists. Nothing was changed.';
  end if;
end $preflight$;

create table wfo.wfo_payroll_authority (
  authority_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization (organization_id),
  name text not null,
  country_code text,
  statutory_codes text[] not null default '{}',
  payment_due_day smallint,
  payment_due_month_offset smallint,
  return_frequency text,
  return_due_day smallint,
  return_due_month_offset smallint,
  registration_label text,
  registration_number text,
  status boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  updated_by_auth_user_id uuid,
  constraint wfo_payroll_authority_name_check check (btrim(name) <> ''),
  constraint wfo_payroll_authority_pay_day_check check (payment_due_day is null or payment_due_day between 1 and 31),
  constraint wfo_payroll_authority_pay_offset_check check (payment_due_month_offset is null or payment_due_month_offset in (0, 1)),
  constraint wfo_payroll_authority_return_freq_check check (return_frequency is null or return_frequency in ('monthly', 'quarterly', 'annual', 'none')),
  constraint wfo_payroll_authority_return_day_check check (return_due_day is null or return_due_day between 1 and 31),
  constraint wfo_payroll_authority_return_offset_check check (return_due_month_offset is null or return_due_month_offset in (0, 1))
);
create unique index ux_wfo_payroll_authority_name on wfo.wfo_payroll_authority (organization_id, lower(name));
create index ix_wfo_payroll_authority_org on wfo.wfo_payroll_authority (organization_id);

create table wfo.wfo_payroll_statutory_payment (
  payment_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization (organization_id),
  run_id uuid not null references wfo.wfo_payroll_run (run_id),
  authority_id uuid not null references wfo.wfo_payroll_authority (authority_id),
  paid_on date not null,
  amount numeric(14, 2) not null,
  reference_number text not null,
  bank_account_note text,
  status text not null default 'recorded',
  void_reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  updated_by_auth_user_id uuid,
  voided_at timestamptz,
  voided_by_auth_user_id uuid,
  constraint wfo_payroll_statutory_payment_amount_check check (amount > 0),
  constraint wfo_payroll_statutory_payment_reference_check check (btrim(reference_number) <> ''),
  constraint wfo_payroll_statutory_payment_status_check check (status in ('recorded', 'voided'))
);
create index ix_wfo_payroll_statutory_payment_run on wfo.wfo_payroll_statutory_payment (run_id, authority_id);
create index ix_wfo_payroll_statutory_payment_org on wfo.wfo_payroll_statutory_payment (organization_id);

create table wfo.wfo_payroll_statutory_filing (
  filing_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization (organization_id),
  authority_id uuid not null references wfo.wfo_payroll_authority (authority_id),
  period_start date not null,
  period_end date not null,
  filed_on date not null,
  acknowledgement_number text not null,
  status text not null default 'recorded',
  void_reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  updated_by_auth_user_id uuid,
  voided_at timestamptz,
  voided_by_auth_user_id uuid,
  constraint wfo_payroll_statutory_filing_period_check check (period_end >= period_start),
  constraint wfo_payroll_statutory_filing_ack_check check (btrim(acknowledgement_number) <> ''),
  constraint wfo_payroll_statutory_filing_status_check check (status in ('recorded', 'voided'))
);
create index ix_wfo_payroll_statutory_filing_authority on wfo.wfo_payroll_statutory_filing (authority_id, period_start);
create index ix_wfo_payroll_statutory_filing_org on wfo.wfo_payroll_statutory_filing (organization_id);

alter table wfo.wfo_payroll_authority enable row level security;
alter table wfo.wfo_payroll_statutory_payment enable row level security;
alter table wfo.wfo_payroll_statutory_filing enable row level security;
revoke all on table wfo.wfo_payroll_authority, wfo.wfo_payroll_statutory_payment, wfo.wfo_payroll_statutory_filing from public, anon, authenticated;
grant select on wfo.wfo_payroll_authority, wfo.wfo_payroll_statutory_payment, wfo.wfo_payroll_statutory_filing to authenticated;

create policy active_organization_only on wfo.wfo_payroll_authority as restrictive for all to authenticated
  using ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())))
  with check ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())));
create policy must_change_password_guard on wfo.wfo_payroll_authority as restrictive for all to authenticated
  using (((select admin.fn_session_must_change_password()) is not true)) with check (((select admin.fn_session_must_change_password()) is not true));
create policy wfo_payroll_authority_select on wfo.wfo_payroll_authority for select
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_PAYROLL_STATUTORY']::text[], 'READ'));
create policy active_organization_only on wfo.wfo_payroll_statutory_payment as restrictive for all to authenticated
  using ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())))
  with check ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())));
create policy must_change_password_guard on wfo.wfo_payroll_statutory_payment as restrictive for all to authenticated
  using (((select admin.fn_session_must_change_password()) is not true)) with check (((select admin.fn_session_must_change_password()) is not true));
create policy wfo_payroll_statutory_payment_select on wfo.wfo_payroll_statutory_payment for select
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_PAYROLL_STATUTORY']::text[], 'READ'));
create policy active_organization_only on wfo.wfo_payroll_statutory_filing as restrictive for all to authenticated
  using ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())))
  with check ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())));
create policy must_change_password_guard on wfo.wfo_payroll_statutory_filing as restrictive for all to authenticated
  using (((select admin.fn_session_must_change_password()) is not true)) with check (((select admin.fn_session_must_change_password()) is not true));
create policy wfo_payroll_statutory_filing_select on wfo.wfo_payroll_statutory_filing for select
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_PAYROLL_STATUTORY']::text[], 'READ'));

create function wfo.fn_payroll_statutory_obligations(p_organization_id bigint, p_due_soon_days integer default 10) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_today date := current_date;
  v_currency text;
  v_rows jsonb;
  v_drafts integer;
  v_filed_year integer;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_STATUTORY'], 'READ') then
    raise exception 'You do not have READ permission on Taxes and statutory.' using errcode = '42501';
  end if;
  if p_due_soon_days is null or p_due_soon_days < 0 or p_due_soon_days > 365 then
    raise exception 'Days must be from 0 to 365.' using errcode = '23514';
  end if;
  select nullif(btrim(o.currency_code), '') into v_currency from admin.organization o where o.organization_id = p_organization_id;
  select count(*) into v_drafts from wfo.wfo_payroll_run r where r.organization_id = p_organization_id and r.status = 'draft';
  select count(*) into v_filed_year from wfo.wfo_payroll_statutory_filing f where f.organization_id = p_organization_id and f.status = 'recorded' and extract(year from f.filed_on) = extract(year from v_today);

  select coalesce(jsonb_agg(jsonb_build_object(
           'run_id', x.run_id, 'payroll_month', x.m, 'authority_id', x.authority_id, 'authority_name', x.authority_name,
           'amount_owed_employee', x.owed_emp, 'amount_owed_employer', x.owed_er, 'due_date', x.due, 'amount_paid', x.paid, 'status', x.st,
           'filing_status', case when x.filing_id is null then 'not_filed' else 'filed' end, 'filing_id', x.filing_id, 'filed_on', x.filed_on, 'acknowledgement_number', x.ack,
           'payments', x.payments) order by x.m desc, x.authority_name), '[]'::jsonb) into v_rows
  from (
    select y.*,
           case when y.paid >= y.owed_emp + y.owed_er then 'paid'
                when y.due is null then 'rule_missing'
                when y.due < v_today then 'overdue'
                when y.due <= v_today + p_due_soon_days then 'due_soon'
                else 'upcoming' end as st
    from (
      select r.run_id, coalesce(r.payroll_month, r.period_start) as m, a.authority_id, a.name as authority_name,
             o.owed_emp, o.owed_er,
             case when a.payment_due_day is null then null
                  else (date_trunc('month', coalesce(r.payroll_month, r.period_start)) + coalesce(a.payment_due_month_offset, 0) * interval '1 month'
                        + (least(a.payment_due_day, extract(day from (date_trunc('month', coalesce(r.payroll_month, r.period_start)) + coalesce(a.payment_due_month_offset, 0) * interval '1 month' + interval '1 month - 1 day'))::int) - 1) * interval '1 day')::date end as due,
             coalesce((select sum(p.amount) from wfo.wfo_payroll_statutory_payment p where p.run_id = r.run_id and p.authority_id = a.authority_id and p.status = 'recorded'), 0) as paid,
             f.filing_id, f.filed_on, f.acknowledgement_number as ack,
             coalesce((select jsonb_agg(jsonb_build_object('payment_id', p.payment_id, 'paid_on', p.paid_on, 'amount', p.amount, 'reference_number', p.reference_number, 'bank_account_note', p.bank_account_note,
                        'status', p.status, 'void_reason', p.void_reason) order by p.paid_on, p.created_at)
                       from wfo.wfo_payroll_statutory_payment p where p.run_id = r.run_id and p.authority_id = a.authority_id), '[]'::jsonb) as payments
      from wfo.wfo_payroll_run r
      join wfo.wfo_payroll_authority a on a.organization_id = r.organization_id and a.status
      cross join lateral (
        select coalesce(sum(d.amount) filter (where d.borne_by = 'employee'), 0) as owed_emp, coalesce(sum(d.amount) filter (where d.borne_by = 'employer'), 0) as owed_er
        from wfo.wfo_payslip_deduction d join wfo.wfo_payslip s on s.payslip_id = d.payslip_id
        where s.run_id = r.run_id and s.organization_id = r.organization_id and d.statutory_code = any (a.statutory_codes)
      ) o
      left join lateral (
        select f2.filing_id, f2.filed_on, f2.acknowledgement_number from wfo.wfo_payroll_statutory_filing f2
        where f2.authority_id = a.authority_id and f2.status = 'recorded'
          and f2.period_start <= coalesce(r.payroll_month, r.period_start) and f2.period_end >= (date_trunc('month', coalesce(r.payroll_month, r.period_start)) + interval '1 month - 1 day')::date
        order by f2.filed_on desc limit 1
      ) f on true
      where r.organization_id = p_organization_id and r.status in ('processing', 'processed') and (o.owed_emp + o.owed_er) > 0
    ) y
  ) x;

  return jsonb_build_object('organization_id', p_organization_id, 'currency_code', v_currency, 'today', v_today, 'due_soon_days', p_due_soon_days,
                            'draft_runs', v_drafts, 'filed_this_year', v_filed_year, 'rows', v_rows);
end
$f$;

create function wfo.fn_payroll_statutory_save_authority(p_organization_id bigint, p_authority_id uuid, p_payload jsonb) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_name text;
  v_codes text[];
  v_clash text;
  v_status boolean;
  v_row wfo.wfo_payroll_authority;
  v_freq text;
  v_pd smallint; v_po smallint; v_rd smallint; v_ro smallint;
  v_txt text;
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
  if p_authority_id is null then
    if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_STATUTORY'], 'CREATE') then
      raise exception 'You do not have CREATE permission on Taxes and statutory.' using errcode = '42501';
    end if;
  else
    if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_STATUTORY'], 'UPDATE') then
      raise exception 'You do not have UPDATE permission on Taxes and statutory.' using errcode = '42501';
    end if;
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'Authority details are required.' using errcode = '23514';
  end if;
  v_name := btrim(coalesce(p_payload ->> 'name', ''));
  if v_name = '' then raise exception 'Enter the authority''s name.' using errcode = '23514'; end if;
  if p_payload ? 'statutory_codes' and jsonb_typeof(p_payload -> 'statutory_codes') <> 'array' then
    raise exception 'Statutory codes must be a list.' using errcode = '23514';
  end if;
  select coalesce(array_agg(distinct upper(btrim(c))) filter (where btrim(c) <> ''), '{}') into v_codes from jsonb_array_elements_text(coalesce(p_payload -> 'statutory_codes', '[]'::jsonb)) c;

  v_txt := nullif(btrim(coalesce(p_payload ->> 'payment_due_day', '')), '');
  if v_txt is not null and (v_txt !~ '^[0-9]{1,2}$' or v_txt::int not between 1 and 31) then raise exception 'The payment due day must be a whole number from 1 to 31, or empty.' using errcode = '23514'; end if;
  v_pd := v_txt::smallint;
  v_txt := nullif(btrim(coalesce(p_payload ->> 'payment_due_month_offset', '')), '');
  if v_txt is not null and v_txt not in ('0', '1') then raise exception 'The payment month must be 0 (the pay month) or 1 (the next month).' using errcode = '23514'; end if;
  v_po := case when v_pd is null then null else coalesce(v_txt::smallint, 0::smallint) end;
  v_freq := nullif(lower(btrim(coalesce(p_payload ->> 'return_frequency', ''))), '');
  if v_freq is not null and v_freq not in ('monthly', 'quarterly', 'annual', 'none') then raise exception 'The return frequency must be monthly, quarterly, annual or none.' using errcode = '23514'; end if;
  v_txt := nullif(btrim(coalesce(p_payload ->> 'return_due_day', '')), '');
  if v_txt is not null and (v_txt !~ '^[0-9]{1,2}$' or v_txt::int not between 1 and 31) then raise exception 'The return due day must be a whole number from 1 to 31, or empty.' using errcode = '23514'; end if;
  v_rd := v_txt::smallint;
  v_txt := nullif(btrim(coalesce(p_payload ->> 'return_due_month_offset', '')), '');
  if v_txt is not null and v_txt not in ('0', '1') then raise exception 'The return month must be 0 (the pay month) or 1 (the next month).' using errcode = '23514'; end if;
  v_ro := case when v_rd is null then null else coalesce(v_txt::smallint, 0::smallint) end;
  v_status := coalesce((p_payload ->> 'status')::boolean, true);

  if exists (select 1 from wfo.wfo_payroll_authority a where a.organization_id = p_organization_id and lower(a.name) = lower(v_name) and a.authority_id is distinct from p_authority_id) then
    raise exception 'An authority named "%" already exists.', v_name using errcode = '23505';
  end if;
  if v_status and cardinality(v_codes) > 0 then
    select a.name into v_clash from wfo.wfo_payroll_authority a
    where a.organization_id = p_organization_id and a.status and a.authority_id is distinct from p_authority_id and a.statutory_codes && v_codes limit 1;
    if v_clash is not null then raise exception 'A statutory code is already assigned to %. A code may belong to one authority.', v_clash using errcode = '23505'; end if;
  end if;

  if p_authority_id is null then
    insert into wfo.wfo_payroll_authority (organization_id, name, country_code, statutory_codes, payment_due_day, payment_due_month_offset, return_frequency, return_due_day, return_due_month_offset,
                                           registration_label, registration_number, status, created_by_auth_user_id, updated_by_auth_user_id)
    values (p_organization_id, v_name, nullif(btrim(coalesce(p_payload ->> 'country_code', '')), ''), v_codes, v_pd, v_po, v_freq, v_rd, v_ro,
            nullif(btrim(coalesce(p_payload ->> 'registration_label', '')), ''), nullif(btrim(coalesce(p_payload ->> 'registration_number', '')), ''), v_status, auth.uid(), auth.uid())
    returning * into v_row;
  else
    update wfo.wfo_payroll_authority set name = v_name, country_code = nullif(btrim(coalesce(p_payload ->> 'country_code', '')), ''), statutory_codes = v_codes, payment_due_day = v_pd,
           payment_due_month_offset = v_po, return_frequency = v_freq, return_due_day = v_rd, return_due_month_offset = v_ro,
           registration_label = nullif(btrim(coalesce(p_payload ->> 'registration_label', '')), ''), registration_number = nullif(btrim(coalesce(p_payload ->> 'registration_number', '')), ''),
           status = v_status, updated_at = now(), updated_by_auth_user_id = auth.uid()
    where authority_id = p_authority_id and organization_id = p_organization_id
    returning * into v_row;
    if not found then raise exception 'That authority does not exist in this organization.' using errcode = 'P0002'; end if;
  end if;
  return to_jsonb(v_row) - 'created_by_auth_user_id' - 'updated_by_auth_user_id';
end
$f$;

create function wfo.fn_payroll_statutory_record_payment(p_organization_id bigint, p_run_id uuid, p_authority_id uuid, p_payload jsonb) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_run_org bigint; v_run_status text;
  v_amount numeric; v_paid_on date; v_ref text;
  v_row wfo.wfo_payroll_statutory_payment;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_STATUTORY'], 'UPDATE') then
    raise exception 'You do not have UPDATE permission on Taxes and statutory.' using errcode = '42501';
  end if;
  select r.organization_id, r.status into v_run_org, v_run_status from wfo.wfo_payroll_run r where r.run_id = p_run_id;
  if not found then raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002'; end if;
  if v_run_org is distinct from p_organization_id then raise exception 'That run is not in your active organization.' using errcode = '42501'; end if;
  if v_run_status not in ('processing', 'processed') then raise exception 'Payments can only be recorded for an approved run' using errcode = '23514'; end if;
  if not exists (select 1 from wfo.wfo_payroll_authority a where a.authority_id = p_authority_id and a.organization_id = p_organization_id and a.status) then
    raise exception 'That authority does not exist or is not active in this organization.' using errcode = 'P0002';
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then raise exception 'Payment details are required.' using errcode = '23514'; end if;
  begin v_amount := round((p_payload ->> 'amount')::numeric, 2); exception when others then v_amount := null; end;
  if v_amount is null or v_amount <= 0 then raise exception 'Enter an amount above zero.' using errcode = '23514'; end if;
  begin v_paid_on := (p_payload ->> 'paid_on')::date; exception when others then v_paid_on := null; end;
  if v_paid_on is null then raise exception 'Enter the date the payment was made.' using errcode = '23514'; end if;
  v_ref := btrim(coalesce(p_payload ->> 'reference_number', ''));
  if v_ref = '' then raise exception 'Enter the challan or reference number.' using errcode = '23514'; end if;
  insert into wfo.wfo_payroll_statutory_payment (organization_id, run_id, authority_id, paid_on, amount, reference_number, bank_account_note, created_by_auth_user_id, updated_by_auth_user_id)
  values (p_organization_id, p_run_id, p_authority_id, v_paid_on, v_amount, v_ref, nullif(btrim(coalesce(p_payload ->> 'bank_account_note', '')), ''), auth.uid(), auth.uid())
  returning * into v_row;
  return to_jsonb(v_row) - 'created_by_auth_user_id' - 'updated_by_auth_user_id';
end
$f$;

create function wfo.fn_payroll_statutory_record_filing(p_organization_id bigint, p_authority_id uuid, p_payload jsonb) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_start date; v_end date; v_filed date; v_ack text;
  v_row wfo.wfo_payroll_statutory_filing;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_STATUTORY'], 'UPDATE') then
    raise exception 'You do not have UPDATE permission on Taxes and statutory.' using errcode = '42501';
  end if;
  if not exists (select 1 from wfo.wfo_payroll_authority a where a.authority_id = p_authority_id and a.organization_id = p_organization_id and a.status) then
    raise exception 'That authority does not exist or is not active in this organization.' using errcode = 'P0002';
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then raise exception 'Filing details are required.' using errcode = '23514'; end if;
  begin v_start := (p_payload ->> 'period_start')::date; v_end := (p_payload ->> 'period_end')::date; exception when others then v_start := null; end;
  if v_start is null or v_end is null then raise exception 'Enter the period the return covers, from and to.' using errcode = '23514'; end if;
  if v_end < v_start then raise exception 'The period must end on or after it starts.' using errcode = '23514'; end if;
  begin v_filed := (p_payload ->> 'filed_on')::date; exception when others then v_filed := null; end;
  if v_filed is null then raise exception 'Enter the date the return was filed.' using errcode = '23514'; end if;
  v_ack := btrim(coalesce(p_payload ->> 'acknowledgement_number', ''));
  if v_ack = '' then raise exception 'Enter the acknowledgement number.' using errcode = '23514'; end if;
  insert into wfo.wfo_payroll_statutory_filing (organization_id, authority_id, period_start, period_end, filed_on, acknowledgement_number, created_by_auth_user_id, updated_by_auth_user_id)
  values (p_organization_id, p_authority_id, v_start, v_end, v_filed, v_ack, auth.uid(), auth.uid())
  returning * into v_row;
  return to_jsonb(v_row) - 'created_by_auth_user_id' - 'updated_by_auth_user_id';
end
$f$;

create function wfo.fn_payroll_statutory_void(p_organization_id bigint, p_kind text, p_id uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_reason text := btrim(coalesce(p_reason, ''));
  v_org bigint; v_status text;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_STATUTORY'], 'UPDATE') then
    raise exception 'You do not have UPDATE permission on Taxes and statutory.' using errcode = '42501';
  end if;
  if v_reason = '' then raise exception 'Give a reason for voiding this entry.' using errcode = '23514'; end if;
  if p_kind = 'payment' then
    select organization_id, status into v_org, v_status from wfo.wfo_payroll_statutory_payment where payment_id = p_id;
  elsif p_kind = 'filing' then
    select organization_id, status into v_org, v_status from wfo.wfo_payroll_statutory_filing where filing_id = p_id;
  else
    raise exception 'Choose payment or filing.' using errcode = '23514';
  end if;
  if not found then raise exception 'That entry does not exist.' using errcode = 'P0002'; end if;
  if v_org is distinct from p_organization_id then raise exception 'That record is not in your active organization.' using errcode = '42501'; end if;
  if v_status <> 'recorded' then raise exception 'That entry is already voided.' using errcode = '23514'; end if;
  -- the row is KEPT: only its status and the reason change
  if p_kind = 'payment' then
    update wfo.wfo_payroll_statutory_payment set status = 'voided', void_reason = v_reason, voided_at = now(), voided_by_auth_user_id = auth.uid(), updated_at = now(), updated_by_auth_user_id = auth.uid() where payment_id = p_id;
  else
    update wfo.wfo_payroll_statutory_filing set status = 'voided', void_reason = v_reason, voided_at = now(), voided_by_auth_user_id = auth.uid(), updated_at = now(), updated_by_auth_user_id = auth.uid() where filing_id = p_id;
  end if;
  return jsonb_build_object('kind', p_kind, 'id', p_id, 'status', 'voided', 'void_reason', v_reason);
end
$f$;

create function wfo.fn_payroll_statutory_payment_sheet(p_organization_id bigint, p_authority_id uuid, p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_auth wfo.wfo_payroll_authority;
  v_obl jsonb;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_STATUTORY'], 'READ') then
    raise exception 'You do not have READ permission on Taxes and statutory.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_STATUTORY'], 'EXPORT') then
    raise exception 'You do not have EXPORT permission on Taxes and statutory.' using errcode = '42501';
  end if;
  select * into v_auth from wfo.wfo_payroll_authority a where a.authority_id = p_authority_id and a.organization_id = p_organization_id;
  if not found then raise exception 'That authority does not exist in this organization.' using errcode = 'P0002'; end if;
  if p_from is null or p_to is null or p_to < p_from then raise exception 'Give a start and an end date, the end not before the start.' using errcode = '23514'; end if;
  v_obl := wfo.fn_payroll_statutory_obligations(p_organization_id, 10);
  select coalesce(jsonb_agg(x order by x ->> 'payroll_month'), '[]'::jsonb) into v_rows
  from jsonb_array_elements(v_obl -> 'rows') x
  where x ->> 'authority_id' = p_authority_id::text and (x ->> 'payroll_month')::date between date_trunc('month', p_from)::date and p_to;
  return jsonb_build_object('authority_name', v_auth.name, 'registration_label', v_auth.registration_label, 'registration_number', v_auth.registration_number,
                            'currency_code', v_obl -> 'currency_code', 'from', p_from, 'to', p_to, 'rows', v_rows);
end
$f$;

revoke all on function wfo.fn_payroll_statutory_obligations(bigint, integer) from public, anon;
grant execute on function wfo.fn_payroll_statutory_obligations(bigint, integer) to authenticated;
revoke all on function wfo.fn_payroll_statutory_save_authority(bigint, uuid, jsonb) from public, anon;
grant execute on function wfo.fn_payroll_statutory_save_authority(bigint, uuid, jsonb) to authenticated;
revoke all on function wfo.fn_payroll_statutory_record_payment(bigint, uuid, uuid, jsonb) from public, anon;
grant execute on function wfo.fn_payroll_statutory_record_payment(bigint, uuid, uuid, jsonb) to authenticated;
revoke all on function wfo.fn_payroll_statutory_record_filing(bigint, uuid, jsonb) from public, anon;
grant execute on function wfo.fn_payroll_statutory_record_filing(bigint, uuid, jsonb) to authenticated;
revoke all on function wfo.fn_payroll_statutory_void(bigint, text, uuid, text) from public, anon;
grant execute on function wfo.fn_payroll_statutory_void(bigint, text, uuid, text) to authenticated;
revoke all on function wfo.fn_payroll_statutory_payment_sheet(bigint, uuid, date, date) from public, anon;
grant execute on function wfo.fn_payroll_statutory_payment_sheet(bigint, uuid, date, date) to authenticated;

do $postcheck$
declare v_f text; v_t text;
begin
  foreach v_t in array array['wfo.wfo_payroll_authority', 'wfo.wfo_payroll_statutory_payment', 'wfo.wfo_payroll_statutory_filing'] loop
    if not (select relrowsecurity from pg_class where oid = v_t::regclass) then raise exception 'PAYROLL_STATUTORY_DRIFT: row level security is not on for %. Rolling back.', v_t; end if;
    if has_table_privilege('authenticated', v_t, 'insert') or has_table_privilege('authenticated', v_t, 'update') or has_table_privilege('authenticated', v_t, 'delete')
       or has_any_column_privilege('authenticated', v_t, 'insert,update') or has_table_privilege('anon', v_t, 'select') then
      raise exception 'PAYROLL_STATUTORY_DRIFT: authenticated can write % directly, or anon can read it. Rolling back.', v_t;
    end if;
    if (select count(*) from pg_policies where schemaname = 'wfo' and tablename = split_part(v_t, '.', 2)) <> 3 or exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = split_part(v_t, '.', 2) and cmd <> 'SELECT' and permissive = 'PERMISSIVE') then
      raise exception 'PAYROLL_STATUTORY_DRIFT: % must have 2 restrictive guards and one select policy only. Rolling back.', v_t;
    end if;
    if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = split_part(v_t, '.', 2) and cmd = 'DELETE') then raise exception 'PAYROLL_STATUTORY_DRIFT: % has a delete policy. Rolling back.', v_t; end if;
  end loop;
  if exists (select 1 from wfo.wfo_payroll_authority) or exists (select 1 from wfo.wfo_payroll_statutory_payment) or exists (select 1 from wfo.wfo_payroll_statutory_filing) then
    raise exception 'PAYROLL_STATUTORY_DRIFT: a statutory table is not empty. Rolling back.';
  end if;
  foreach v_f in array array['wfo.fn_payroll_statutory_obligations(bigint,integer)', 'wfo.fn_payroll_statutory_save_authority(bigint,uuid,jsonb)', 'wfo.fn_payroll_statutory_record_payment(bigint,uuid,uuid,jsonb)', 'wfo.fn_payroll_statutory_record_filing(bigint,uuid,jsonb)', 'wfo.fn_payroll_statutory_void(bigint,text,uuid,text)', 'wfo.fn_payroll_statutory_payment_sheet(bigint,uuid,date,date)'] loop
    if to_regprocedure(v_f) is null then raise exception 'PAYROLL_STATUTORY_DRIFT: % was not created. Rolling back.', v_f; end if;
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_f)) or has_function_privilege('anon', to_regprocedure(v_f), 'execute')
       or has_function_privilege('public', to_regprocedure(v_f), 'execute') or not has_function_privilege('authenticated', to_regprocedure(v_f), 'execute')
       or (select proconfig from pg_proc where oid = to_regprocedure(v_f)) is null then
      raise exception 'PAYROLL_STATUTORY_DRIFT: security definer, search_path or execute grants on % are wrong. Rolling back.', v_f;
    end if;
  end loop;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102200000', 'payroll_statutory');

commit;
