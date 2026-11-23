-- PROPOSED -- NOT APPLIED. Payroll program, file 41 (checklist C4): currency and legal entity foundation. Requirement IDs: CUR-01, CUR-02, CUR-04, CUR-05, CUR-06; RUN-06 (structure only).
-- Records itself in supabase_migrations.schema_migrations as 20261112100000 (name currency_legal_entity_foundation). Apply AFTER every file already live (the newest is 20261111096000, the tax-forms migrations; checked on production 11 Nov).
-- No app change is needed before or after: nothing in the app reads the new columns yet, and every existing flow keeps working (see "WHAT DOES NOT CHANGE").
--
-- HOW THE LEGAL ENTITY IS STORED
--   mfin.legal_entity.id is a uuid, so every payroll table gets a NEW column legal_entity_uuid uuid (nullable, references mfin.legal_entity(id), on delete restrict). The old
--   bigint legal_entity_id columns (wfo_payroll_run, wfo_payslip, wfo_payroll_component_config) are KEPT, untouched: they cannot point at a uuid, they are NULL in every live row (3, 12 and 16
--   rows, DB-FACTS 10 Nov) and have no foreign key. Nothing is dropped in this file.
--   An employee's entity is stored on the employee: wfo_employee.legal_entity_uuid. It cannot be derived from the work location (work_location_id is NULL for all 58 employees).
--   A trigger on every table refuses a legal entity that belongs to another organization (23514).
--   NULL means "not assigned yet" on an employee, a run, a payslip, a line, a compensation row, a calendar, an authority, a payment or a filing; and "applies to every entity of the
--   organization" on a pay component (wfo_payroll_component_config), which is what the pay-run generator already means by a NULL entity.
--
-- HOW CURRENCY DEFAULTS FROM THE ENTITY'S FUNCTIONAL CURRENCY
--   The entity's currency is mfin.legal_entity.functional_currency_code (character(3); it already exists and all nine live entities have one, so no column is added).
--   A payroll run or payslip that NAMES a legal entity and omits its currency receives the entity's functional currency; one that names both must agree, otherwise 23514
--   "This run pays in <X> but the legal entity's currency is <Y>." A row with no entity behaves exactly as today. Pay lines (earning and deduction) must carry their payslip's currency.
--   Not done here, on purpose: the pay-run generator still takes the currency from admin.organization and falls back to USD when it is blank. Replacing that is the generator change (files 41a and 51),
--   because it is a function replacement with its own md5 guard.
--
-- WHAT IT DOES (and in this order)
--   A  mfin.legal_entity gets a shape check on functional_currency_code (three capital letters, or NULL). The preflight refuses to run if any existing row breaks it.
--   B  legal_entity_uuid on 11 tables: wfo_employee, wfo_employee_compensation, wfo_payroll_component_config, wfo_payroll_run, wfo_payslip, wfo_payslip_earning, wfo_payslip_deduction,
--      wfo_payroll_calendar, wfo_payroll_authority, wfo_payroll_statutory_payment, wfo_payroll_statutory_filing.
--   C  currency_code char(3) on the two tables that hold an amount with none: wfo_payroll_statutory_payment.amount (filled from its run) and wfo_payroll_component_config.fixed_amount (left NULL = "the run's currency").
--   D  BACKFILL, deterministic only. An organization with EXACTLY ONE row in mfin.legal_entity gives that entity to its employees, calendar, authorities and filings. Nothing is guessed:
--      * An organization with two or more entities (org 178: DTS LLC USD and DTS PVT LTD INR) is left NULL. The owner fills those employees from the list printed by the VERIFY file.
--      * Runs, payslips and lines are backfilled ONLY while they are 'draft' (an approved or published row is immutable: the file never touches it) and ONLY when their currency equals the
--        entity's functional currency (org 180's two runs are USD while its single entity is INR: they stay NULL and are listed).
--      * Compensation rows follow their employee's entity only where the row's currency equals the entity's currency.
--      * Pay components stay NULL (a NULL entity means every entity; see above).
--   E  mfin.fx_rate (a manual monthly rate table, decision D13 as recommended) and mfin.fn_mfin_save_fx_rate(p_organization_id bigint, p_payload jsonb), the only write path.
--      READ and UPDATE are checked on the Setup interface MFIN_ADM_SETUP (the owner can name another: it appears twice in this file). No API call of any kind (design lock D-26).
--      IF D13 IS REVERSED, remove section E from this file (it is self-contained) before applying.
--   F  Triggers, created AFTER the backfill so that they never see it: legal entity must belong to the row's organization (all 11 tables); run and payslip currency must match the entity's;
--      a pay line's currency must equal its payslip's. Existing rows are not touched, and a trigger fires only on INSERT or on an UPDATE that changes the entity, the currency or the payslip link.
--   G  Float money columns: none are added or changed. DB-FACTS prints no type for several money columns (total_gross, total_deductions, total_net, gross_pay, net_pay), so the VERIFY file
--      lists every real or double precision column in wfo and mfin; any it finds becomes a numeric twin in a later file.
--
-- WHAT DOES NOT CHANGE: the pay-run generator, readiness, approve and publish functions, payslips, compensation reads and every screen. The bigint legal_entity_id columns. Published and approved rows.
-- Backfill side effects to read in the NOTICE output: UPDATEs on wfo_employee, wfo_employee_compensation, wfo_payroll_calendar and the statutory tables fire any user trigger those tables already have
-- (audit stamps). The preflight prints them. Unverified against the live database.
--
-- Errors: 23514 (entity of another organization, currency mismatch, invalid FX input), 28000 (no usable session or password change required), 42501 (another organization, or no privilege).

begin;

do $preflight$
declare v_missing text[] := '{}'; v_t text; v_bad integer; v_trg text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112100000') then
    raise exception 'C4_DRIFT: ledger row 20261112100000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261111092000') then
    raise exception 'C4_DRIFT: ledger row 20261111092000 (bulk_selected_decisions) is missing: this database is not at the state the file was written for. Nothing was changed.';
  end if;
  foreach v_t in array array['admin.organization', 'mfin.legal_entity', 'wfo.wfo_employee', 'wfo.wfo_employee_compensation', 'wfo.wfo_payroll_component_config', 'wfo.wfo_payroll_run', 'wfo.wfo_payslip',
                              'wfo.wfo_payslip_earning', 'wfo.wfo_payslip_deduction', 'wfo.wfo_payroll_calendar', 'wfo.wfo_payroll_authority', 'wfo.wfo_payroll_statutory_payment', 'wfo.wfo_payroll_statutory_filing'] loop
    if to_regclass(v_t) is null then v_missing := array_append(v_missing, v_t); end if;
  end loop;
  if cardinality(v_missing) > 0 then
    raise exception 'C4_DRIFT: missing tables: %. Nothing was changed.', array_to_string(v_missing, ', ');
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception 'C4_DRIFT: an admin helper is missing. Nothing was changed.';
  end if;
  -- The shapes the file was written for (DB-FACTS 10 Nov): uuid entity id, character(3) entity currency, bigint legal_entity_id on the three tables that have one.
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'legal_entity' and column_name = 'id' and data_type = 'uuid')
     or not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'legal_entity' and column_name = 'functional_currency_code' and data_type = 'character') then
    raise exception 'C4_DRIFT: mfin.legal_entity.id is not uuid or functional_currency_code is not character. Nothing was changed.';
  end if;
  foreach v_t in array array['wfo_payroll_run', 'wfo_payslip', 'wfo_payroll_component_config'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = v_t and column_name = 'legal_entity_id' and data_type = 'bigint') then
      raise exception 'C4_DRIFT: wfo.%.legal_entity_id is not a bigint column. Nothing was changed.', v_t;
    end if;
  end loop;
  -- The bigint columns are NULL everywhere today and there is no rule that maps a bigint to a uuid. If that changed, someone is using them: stop and ask.
  execute 'select (select count(*) from wfo.wfo_payroll_run where legal_entity_id is not null) + (select count(*) from wfo.wfo_payslip where legal_entity_id is not null)'
          ' + (select count(*) from wfo.wfo_payroll_component_config where legal_entity_id is not null)' into v_bad;
  if v_bad > 0 then
    raise exception 'C4_DRIFT: % rows already carry a bigint legal_entity_id and the file has no mapping for them. Nothing was changed.', v_bad;
  end if;
  foreach v_t in array array['wfo_employee', 'wfo_employee_compensation', 'wfo_payroll_component_config', 'wfo_payroll_run', 'wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction',
                              'wfo_payroll_calendar', 'wfo_payroll_authority', 'wfo_payroll_statutory_payment', 'wfo_payroll_statutory_filing'] loop
    if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = v_t and column_name = 'legal_entity_uuid') then
      raise exception 'C4_DRIFT: wfo.%.legal_entity_uuid already exists. Nothing was changed.', v_t;
    end if;
  end loop;
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name in ('wfo_payroll_statutory_payment', 'wfo_payroll_component_config') and column_name = 'currency_code') then
    raise exception 'C4_DRIFT: currency_code already exists on wfo_payroll_statutory_payment or wfo_payroll_component_config. Nothing was changed.';
  end if;
  select count(*) into v_bad from mfin.legal_entity where functional_currency_code is not null and functional_currency_code !~ '^[A-Z]{3}$';
  if v_bad > 0 then
    raise exception 'C4_DRIFT: % legal entities have a functional currency that is not three capital letters; correct them first. Nothing was changed.', v_bad;
  end if;
  if exists (select 1 from pg_constraint where conrelid = 'mfin.legal_entity'::regclass and conname = 'legal_entity_functional_currency_shape_chk')
     or to_regclass('mfin.fx_rate') is not null or to_regprocedure('mfin.fn_mfin_save_fx_rate(bigint,jsonb)') is not null
     or to_regprocedure('wfo.fn_wfo_assert_entity_in_org()') is not null or to_regprocedure('wfo.fn_wfo_guard_entity_currency()') is not null
     or to_regprocedure('wfo.fn_wfo_guard_line_currency()') is not null then
    raise exception 'C4_DRIFT: an object this file creates already exists. Nothing was changed.';
  end if;
  -- Information only: the user triggers the backfill will fire.
  for v_trg in select c.relname || '.' || t.tgname from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
               where n.nspname = 'wfo' and not t.tgisinternal and c.relname in ('wfo_employee', 'wfo_employee_compensation', 'wfo_payroll_calendar', 'wfo_payroll_authority',
                     'wfo_payroll_statutory_payment', 'wfo_payroll_statutory_filing', 'wfo_payroll_run', 'wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction') order by 1 loop
    raise notice 'C4 backfill may fire user trigger %', v_trg;
  end loop;
end $preflight$;

-- A. Shape check on the entity currency (all existing rows pass: the preflight checked).
alter table mfin.legal_entity
  add constraint legal_entity_functional_currency_shape_chk check (functional_currency_code is null or functional_currency_code ~ '^[A-Z]{3}$');

-- B. legal_entity_uuid on the payroll tables.
do $cols$
declare v_t text;
begin
  foreach v_t in array array['wfo_employee', 'wfo_employee_compensation', 'wfo_payroll_component_config', 'wfo_payroll_run', 'wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction',
                              'wfo_payroll_calendar', 'wfo_payroll_authority', 'wfo_payroll_statutory_payment', 'wfo_payroll_statutory_filing'] loop
    execute format('alter table wfo.%I add column legal_entity_uuid uuid references mfin.legal_entity (id)', v_t);
    execute format('create index %I on wfo.%I (legal_entity_uuid) where legal_entity_uuid is not null', 'ix_' || v_t || '_legal_entity_uuid', v_t);
  end loop;
end $cols$;

comment on column wfo.wfo_employee.legal_entity_uuid is 'The legal entity that employs and pays this person. NULL = not assigned yet. Stored here because work_location_id is empty for every employee (C4).';
comment on column wfo.wfo_payroll_component_config.legal_entity_uuid is 'NULL = the component applies to every legal entity of the organization.';

-- C. currency_code where an amount had none.
alter table wfo.wfo_payroll_statutory_payment add column currency_code char(3) check (currency_code ~ '^[A-Z]{3}$');
alter table wfo.wfo_payroll_component_config add column currency_code char(3) check (currency_code ~ '^[A-Z]{3}$');
comment on column wfo.wfo_payroll_component_config.currency_code is 'Currency of fixed_amount. NULL = the currency of the run that uses it.';

-- D. Backfill. Deterministic only (see the header).
create temporary table c4_single_entity on commit drop as
  select le.organization_id, (array_agg(le.id))[1] as legal_entity_id, (array_agg(le.functional_currency_code))[1] as currency_code
  from mfin.legal_entity le group by le.organization_id having count(*) = 1;

update wfo.wfo_employee e set legal_entity_uuid = s.legal_entity_id
  from c4_single_entity s where s.organization_id = e.organization_id and e.legal_entity_uuid is null;

update wfo.wfo_payroll_calendar c set legal_entity_uuid = s.legal_entity_id
  from c4_single_entity s where s.organization_id = c.organization_id and c.legal_entity_uuid is null;
update wfo.wfo_payroll_authority a set legal_entity_uuid = s.legal_entity_id
  from c4_single_entity s where s.organization_id = a.organization_id and a.legal_entity_uuid is null;
update wfo.wfo_payroll_statutory_filing f set legal_entity_uuid = s.legal_entity_id
  from c4_single_entity s where s.organization_id = f.organization_id and f.legal_entity_uuid is null;

-- Compensation follows its employee, only where the row's own currency equals the entity's.
update wfo.wfo_employee_compensation c set legal_entity_uuid = e.legal_entity_uuid
  from wfo.wfo_employee e join mfin.legal_entity le on le.id = e.legal_entity_uuid
  where e.employee_id = c.employee_id and e.legal_entity_uuid is not null and c.legal_entity_uuid is null
    and c.currency_code is not null and btrim(c.currency_code) = le.functional_currency_code;

-- Draft runs, then their payslips and lines, only where the run's currency equals the entity's.
update wfo.wfo_payroll_run r set legal_entity_uuid = s.legal_entity_id
  from c4_single_entity s where s.organization_id = r.organization_id and r.legal_entity_uuid is null
    and r.status = 'draft' and btrim(r.currency_code) = s.currency_code;
update wfo.wfo_payslip p set legal_entity_uuid = r.legal_entity_uuid
  from wfo.wfo_payroll_run r where r.run_id = p.run_id and r.legal_entity_uuid is not null and p.legal_entity_uuid is null and p.status = 'draft';
update wfo.wfo_payslip_earning l set legal_entity_uuid = p.legal_entity_uuid
  from wfo.wfo_payslip p where p.payslip_id = l.payslip_id and p.legal_entity_uuid is not null and l.legal_entity_uuid is null and p.status = 'draft';
update wfo.wfo_payslip_deduction l set legal_entity_uuid = p.legal_entity_uuid
  from wfo.wfo_payslip p where p.payslip_id = l.payslip_id and p.legal_entity_uuid is not null and l.legal_entity_uuid is null and p.status = 'draft';

-- A statutory payment pays in its run's currency, and follows its run's entity when the run has one.
update wfo.wfo_payroll_statutory_payment pay set currency_code = r.currency_code, legal_entity_uuid = coalesce(pay.legal_entity_uuid, r.legal_entity_uuid)
  from wfo.wfo_payroll_run r where r.run_id = pay.run_id and pay.currency_code is null;

-- E. FX rates: a manual rate table (decision D13). Reading needs READ on MFIN_ADM_SETUP; every write goes through the function.
create table mfin.fx_rate (
  fx_rate_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization (organization_id),
  rate_date date not null,
  from_currency char(3) not null check (from_currency ~ '^[A-Z]{3}$'),
  to_currency char(3) not null check (to_currency ~ '^[A-Z]{3}$'),
  rate numeric(18, 8) not null check (rate > 0),
  source text not null check (btrim(source) <> ''),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  updated_by_auth_user_id uuid,
  constraint fx_rate_pair_check check (from_currency <> to_currency),
  constraint fx_rate_unique unique (organization_id, rate_date, from_currency, to_currency)
);
alter table mfin.fx_rate enable row level security;
create policy fx_rate_select on mfin.fx_rate for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_SETUP'], 'READ'));
revoke all on table mfin.fx_rate from public, anon, authenticated;
grant select on table mfin.fx_rate to authenticated;
comment on table mfin.fx_rate is 'Manual FX rates (D13). Consolidated reports convert at report time; stored payroll amounts never convert. Written only by mfin.fn_mfin_save_fx_rate.';

create function mfin.fn_mfin_save_fx_rate(p_organization_id bigint, p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $fn$
declare
  v_key text; v_row mfin.fx_rate; v_date date; v_from text; v_to text; v_rate numeric; v_source text;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if p_organization_id is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_ADM_SETUP'], 'UPDATE') then
    raise exception 'You do not have UPDATE permission on Setup, so you cannot save exchange rates.' using errcode = '42501';
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'Send the rate as an object with rateDate, fromCurrency, toCurrency, rate and source.' using errcode = '23514';
  end if;
  for v_key in select jsonb_object_keys(p_payload) loop
    if v_key not in ('rateDate', 'fromCurrency', 'toCurrency', 'rate', 'source') then
      raise exception 'Unknown field "%". Send rateDate, fromCurrency, toCurrency, rate and source only.', v_key using errcode = '23514';
    end if;
  end loop;
  begin
    v_date := (p_payload ->> 'rateDate')::date;
    v_rate := (p_payload ->> 'rate')::numeric;
  exception when others then
    raise exception 'Enter the rate date as a date and the rate as a number.' using errcode = '23514';
  end;
  v_from := upper(btrim(coalesce(p_payload ->> 'fromCurrency', '')));
  v_to := upper(btrim(coalesce(p_payload ->> 'toCurrency', '')));
  v_source := btrim(coalesce(p_payload ->> 'source', ''));
  if v_date is null then raise exception 'Enter the date the rate applies to.' using errcode = '23514'; end if;
  if v_from !~ '^[A-Z]{3}$' or v_to !~ '^[A-Z]{3}$' then raise exception 'Currencies are three capital letters, for example USD and INR.' using errcode = '23514'; end if;
  if v_from = v_to then raise exception 'The two currencies must differ.' using errcode = '23514'; end if;
  if v_rate is null or v_rate <= 0 or v_rate >= 1e10 then raise exception 'The rate must be a number greater than 0 and below 10,000,000,000.' using errcode = '23514'; end if;
  if v_source = '' then raise exception 'Say where the rate comes from (for example the bank''s TT rate), so an accountant can check it.' using errcode = '23514'; end if;

  insert into mfin.fx_rate (organization_id, rate_date, from_currency, to_currency, rate, source, created_by_auth_user_id, updated_by_auth_user_id)
  values (p_organization_id, v_date, v_from, v_to, round(v_rate, 8), v_source, auth.uid(), auth.uid())
  on conflict (organization_id, rate_date, from_currency, to_currency)
  do update set rate = excluded.rate, source = excluded.source, updated_at = now(), updated_by_auth_user_id = auth.uid()
  returning * into v_row;
  return jsonb_build_object('fx_rate_id', v_row.fx_rate_id, 'organization_id', v_row.organization_id, 'rate_date', v_row.rate_date,
                            'from_currency', v_row.from_currency, 'to_currency', v_row.to_currency, 'rate', v_row.rate, 'source', v_row.source);
end;
$fn$;
revoke all on function mfin.fn_mfin_save_fx_rate(bigint, jsonb) from public, anon;
grant execute on function mfin.fn_mfin_save_fx_rate(bigint, jsonb) to authenticated;

-- F. Triggers (after the backfill, so they never see it).
create function wfo.fn_wfo_assert_entity_in_org()
returns trigger
language plpgsql
security definer
set search_path = wfo, mfin, pg_temp
as $fn$
begin
  if new.legal_entity_uuid is not null
     and not exists (select 1 from mfin.legal_entity le where le.id = new.legal_entity_uuid and le.organization_id = new.organization_id) then
    raise exception 'That legal entity belongs to another organization.' using errcode = '23514';
  end if;
  return new;
end;
$fn$;
revoke all on function wfo.fn_wfo_assert_entity_in_org() from public, anon, authenticated;

create function wfo.fn_wfo_guard_entity_currency()
returns trigger
language plpgsql
security definer
set search_path = wfo, mfin, pg_temp
as $fn$
declare v_ccy text; v_what text := case tg_table_name when 'wfo_payroll_run' then 'This run' else 'This payslip' end;
begin
  if new.legal_entity_uuid is null then return new; end if;
  select le.functional_currency_code into v_ccy from mfin.legal_entity le where le.id = new.legal_entity_uuid;
  if v_ccy is null then return new; end if; -- an entity with no currency: nothing to compare (the VERIFY file lists these)
  if nullif(btrim(new.currency_code), '') is null then
    new.currency_code := v_ccy;
  elsif btrim(new.currency_code) <> v_ccy then
    raise exception '% pays in % but the legal entity''s currency is %. A payroll must use its legal entity''s currency.', v_what, btrim(new.currency_code), v_ccy using errcode = '23514';
  end if;
  return new;
end;
$fn$;
revoke all on function wfo.fn_wfo_guard_entity_currency() from public, anon, authenticated;

create function wfo.fn_wfo_guard_line_currency()
returns trigger
language plpgsql
security definer
set search_path = wfo, pg_temp
as $fn$
declare v_run_ccy text;
begin
  select r.currency_code into v_run_ccy from wfo.wfo_payslip p join wfo.wfo_payroll_run r on r.run_id = p.run_id where p.payslip_id = new.payslip_id;
  if v_run_ccy is not null and btrim(new.currency_code) is distinct from btrim(v_run_ccy) then
    raise exception 'This line is in % but the run pays in %. Pay lines must use the legal entity''s currency.', btrim(new.currency_code), btrim(v_run_ccy) using errcode = '23514';
  end if;
  return new;
end;
$fn$;
revoke all on function wfo.fn_wfo_guard_line_currency() from public, anon, authenticated;

do $trg$
declare v_t text;
begin
  foreach v_t in array array['wfo_employee', 'wfo_employee_compensation', 'wfo_payroll_component_config', 'wfo_payroll_run', 'wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction',
                              'wfo_payroll_calendar', 'wfo_payroll_authority', 'wfo_payroll_statutory_payment', 'wfo_payroll_statutory_filing'] loop
    execute format('create trigger trg_wfo_00_entity_in_org before insert or update of legal_entity_uuid, organization_id on wfo.%I for each row execute function wfo.fn_wfo_assert_entity_in_org()', v_t);
  end loop;
  foreach v_t in array array['wfo_payroll_run', 'wfo_payslip'] loop
    execute format('create trigger trg_wfo_10_entity_currency before insert or update of legal_entity_uuid, currency_code on wfo.%I for each row execute function wfo.fn_wfo_guard_entity_currency()', v_t);
  end loop;
  foreach v_t in array array['wfo_payslip_earning', 'wfo_payslip_deduction'] loop
    execute format('create trigger trg_wfo_10_line_currency before insert or update of currency_code, payslip_id on wfo.%I for each row execute function wfo.fn_wfo_guard_line_currency()', v_t);
  end loop;
end $trg$;

do $postcheck$
declare v_t text; v_f text;
begin
  foreach v_t in array array['wfo_employee', 'wfo_employee_compensation', 'wfo_payroll_component_config', 'wfo_payroll_run', 'wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction',
                              'wfo_payroll_calendar', 'wfo_payroll_authority', 'wfo_payroll_statutory_payment', 'wfo_payroll_statutory_filing'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = v_t and column_name = 'legal_entity_uuid' and data_type = 'uuid') then
      raise exception 'C4_POSTCHECK: wfo.%.legal_entity_uuid was not created. Rolling back.', v_t;
    end if;
    if not exists (select 1 from pg_trigger where tgrelid = ('wfo.' || v_t)::regclass and tgname = 'trg_wfo_00_entity_in_org' and not tgisinternal) then
      raise exception 'C4_POSTCHECK: the entity-in-organization trigger is missing on wfo.%. Rolling back.', v_t;
    end if;
  end loop;
  if exists (select 1 from wfo.wfo_employee e join mfin.legal_entity le on le.id = e.legal_entity_uuid where le.organization_id <> e.organization_id)
     or exists (select 1 from wfo.wfo_payroll_run r join mfin.legal_entity le on le.id = r.legal_entity_uuid where le.organization_id <> r.organization_id) then
    raise exception 'C4_POSTCHECK: the backfill linked a row to a legal entity of another organization. Rolling back.';
  end if;
  if exists (select 1 from wfo.wfo_payroll_run r join mfin.legal_entity le on le.id = r.legal_entity_uuid where btrim(r.currency_code) <> le.functional_currency_code) then
    raise exception 'C4_POSTCHECK: the backfill gave a run an entity whose currency differs from the run''s. Rolling back.';
  end if;
  if not has_table_privilege('authenticated', 'mfin.fx_rate', 'select') or has_table_privilege('authenticated', 'mfin.fx_rate', 'insert')
     or has_table_privilege('authenticated', 'mfin.fx_rate', 'update') or has_table_privilege('authenticated', 'mfin.fx_rate', 'delete') or has_table_privilege('anon', 'mfin.fx_rate', 'select') then
    raise exception 'C4_POSTCHECK: mfin.fx_rate grants are wrong (authenticated may only select; anon nothing). Rolling back.';
  end if;
  if not (select relrowsecurity from pg_class where oid = 'mfin.fx_rate'::regclass) then
    raise exception 'C4_POSTCHECK: row level security is not on for mfin.fx_rate. Rolling back.';
  end if;
  foreach v_f in array array['mfin.fn_mfin_save_fx_rate(bigint,jsonb)', 'wfo.fn_wfo_assert_entity_in_org()', 'wfo.fn_wfo_guard_entity_currency()', 'wfo.fn_wfo_guard_line_currency()'] loop
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_f)) or has_function_privilege('anon', to_regprocedure(v_f), 'execute') or has_function_privilege('public', to_regprocedure(v_f), 'execute') then
      raise exception 'C4_POSTCHECK: security definer or execute grants on % are wrong. Rolling back.', v_f;
    end if;
  end loop;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_save_fx_rate(bigint,jsonb)', 'execute') then
    raise exception 'C4_POSTCHECK: authenticated cannot execute mfin.fn_mfin_save_fx_rate. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112100000', 'currency_legal_entity_foundation');

commit;
