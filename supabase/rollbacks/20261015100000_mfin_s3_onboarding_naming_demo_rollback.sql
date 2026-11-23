-- Rollback for 20261014100000_mfin_s3_onboarding_naming_demo.sql
-- NOT APPLIED to any database.

begin;

-- PART A: restore the old Money In/Out labels (captured live before this migration ran).
update admin.application_interface ai
   set interface_name = case ai.interface_code when 'MFIN_MI_RECEIPT' then 'Receipt'
         when 'MFIN_MO_PAYMENT' then 'Payment' when 'MFIN_MO_RECEIPT' then 'Receipt' end
  from admin.application a
 where a.application_id = ai.application_id and a.application_code = 'MFIN'
   and ai.interface_code in ('MFIN_MI_RECEIPT','MFIN_MO_PAYMENT','MFIN_MO_RECEIPT');

-- PART C: drop the template parameter -- restore the pre-20261014100000 bodies verbatim (captured live).
create or replace function mfin.fn_mfin_provision_organization_defaults(p_organization_id bigint, p_actor uuid)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org        admin.organization%rowtype;
  v_actor      uuid := p_actor;
  v_app        bigint;
  v_provider   bigint;
  v_country    text;
  v_ccy        text;
  v_le         uuid;
  v_cal        uuid;
  v_book       uuid;
  v_coa        uuid;
  v_fy         jsonb;
  v_term       uuid;
  v_n          int;
  v_out        jsonb := '{}'::jsonb;
begin
  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('mfin.provision:' || p_organization_id::text, 0));

  select * into v_org from admin.organization o where o.organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % does not exist.', p_organization_id;
  end if;

  v_provider := admin.fn_provider_organization_id();
  if v_provider is not null and p_organization_id = v_provider then
    raise exception 'The platform provider organization does not keep MFIN books.' using errcode = '42501';
  end if;

  select a.application_id into v_app from admin.application a where a.application_code = 'MFIN' and a.status = true;
  if v_app is null or not coalesce(admin.fn_effective_organization_application(p_organization_id, v_app), false) then
    raise exception 'MFIN is not available to organization %. Provision the application first.', p_organization_id
      using errcode = '42501';
  end if;

  v_actor := coalesce(v_actor, mfin.fn_mfin_system_actor(p_organization_id));
  if v_actor is null then
    raise exception 'No actor is available to stamp organization %''s MFIN defaults (no authenticated user and no active app user).', p_organization_id;
  end if;

  select upper(c.country_code) into v_country from admin.country c where c.country_id = v_org.country_id;

  select le.id, le.functional_currency_code into v_le, v_ccy
  from mfin.legal_entity le
  where le.organization_id = p_organization_id and le.status = 'ACTIVE'
  order by le.created_at, le.id limit 1;

  if v_le is null then
    v_ccy := upper(btrim(coalesce(v_org.currency_code, '')));
    if v_ccy !~ '^[A-Z]{3}$'
       or not (exists (select 1 from mfin.currency c where c.currency_code = v_ccy)
               or exists (select 1 from mfin.fn_mfin_oob_currency_spec() s where s.currency_code = v_ccy)) then
      select s.currency_code into v_ccy from mfin.fn_mfin_oob_country_currency_spec() s where s.country_code = v_country;
    end if;
    v_ccy := mfin.fn_mfin_ensure_currency(coalesce(v_ccy, 'USD'), v_actor);

    insert into mfin.legal_entity (organization_id, legal_entity_code, legal_name, tax_registration_number,
                                   country_id, functional_currency_code, incorporation_date, status,
                                   created_by, updated_by)
    values (p_organization_id, upper(btrim(v_org.organization_code::text)), btrim(v_org.organization_name::text),
            nullif(btrim(coalesce(v_org.organization_tax_id::text, '')), ''),
            v_org.country_id, v_ccy, v_org.establishment_date, 'ACTIVE', v_actor, v_actor)
    returning id into v_le;
    v_out := v_out || jsonb_build_object('legal_entity', 'created');
  else
    v_ccy := mfin.fn_mfin_ensure_currency(v_ccy, v_actor);
    v_out := v_out || jsonb_build_object('legal_entity', 'adopted');
  end if;

  insert into mfin.legal_entity_currency (legal_entity_id, currency_code, is_functional, status, created_by, updated_by)
  select v_le, v_ccy, true, 'ACTIVE', v_actor, v_actor
  where not exists (select 1 from mfin.legal_entity_currency lec
                    where lec.legal_entity_id = v_le and lec.currency_code = v_ccy);

  select fc.id into v_cal from mfin.fiscal_calendar fc
  where fc.legal_entity_id = v_le and fc.status = 'ACTIVE' order by fc.created_at, fc.id limit 1;
  if v_cal is null then
    insert into mfin.fiscal_calendar (organization_id, legal_entity_id, calendar_code, calendar_name,
                                      year_start_month, year_start_day, status, created_by, updated_by)
    values (p_organization_id, v_le, 'CALENDAR', 'Calendar Year (January – December)', 1, 1, 'ACTIVE', v_actor, v_actor)
    returning id into v_cal;
  end if;
  v_fy := mfin.fn_mfin_ensure_fiscal_years(v_le, (current_date + interval '1 year')::date, v_actor);

  select ab.id into v_book from mfin.accounting_book ab
  where ab.legal_entity_id = v_le and ab.status = 'ACTIVE' order by ab.created_at, ab.id limit 1;
  if v_book is null then
    insert into mfin.accounting_book (organization_id, legal_entity_id, book_code, book_name, book_type,
                                      functional_currency_code, fiscal_calendar_id, status, created_by, updated_by)
    values (p_organization_id, v_le, 'PRIMARY', 'Primary Ledger', 'PRIMARY', v_ccy, v_cal, 'ACTIVE', v_actor, v_actor)
    returning id into v_book;
    v_out := v_out || jsonb_build_object('accounting_book', 'created');
  else
    v_out := v_out || jsonb_build_object('accounting_book', 'adopted');
  end if;

  select coa.id into v_coa from mfin.chart_of_accounts coa
  where coa.legal_entity_id = v_le and coa.coa_code = 'SIMPLE-IT-CONSULTING';
  if v_coa is null and not exists (select 1 from mfin.chart_of_accounts coa where coa.legal_entity_id = v_le) then
    insert into mfin.chart_of_accounts (organization_id, legal_entity_id, coa_code, coa_name, status, created_by, updated_by)
    values (p_organization_id, v_le, 'SIMPLE-IT-CONSULTING', 'Simple IT Consulting Chart of Accounts', 'ACTIVE', v_actor, v_actor)
    returning id into v_coa;
    v_out := v_out || jsonb_build_object('chart_of_accounts', 'created');
  elsif v_coa is null then
    v_out := v_out || jsonb_build_object('chart_of_accounts', 'custom chart present; not modified');
  else
    v_out := v_out || jsonb_build_object('chart_of_accounts', 'completed');
  end if;

  if v_coa is not null then
    with inserted as (
      insert into mfin.account (
        chart_of_accounts_id, account_code, account_name, account_type_code, normal_balance_code,
        allow_posting, allow_manual_posting, control_account, customer_required, vendor_required,
        project_required, department_required, resource_required, tax_code_required, reconciliation_required,
        status, created_by, updated_by)
      select v_coa, s.account_code, s.account_name, s.account_type_code, s.normal_balance_code,
             s.allow_posting, s.allow_manual_posting, s.control_account, s.customer_required, s.vendor_required,
             s.project_required, s.department_required, s.resource_required, s.tax_code_required, s.reconciliation_required,
             'ACTIVE', v_actor, v_actor
      from mfin.fn_mfin_oob_account_spec() s
      where not exists (select 1 from mfin.account a where a.chart_of_accounts_id = v_coa and a.account_code = s.account_code)
      returning 1)
    select count(*) into v_n from inserted;
    v_out := v_out || jsonb_build_object('accounts_created', v_n);

    update mfin.account a
       set parent_account_id = p.id, updated_at = now(), updated_by = v_actor
    from mfin.fn_mfin_oob_account_spec() s
    join mfin.account p on p.chart_of_accounts_id = v_coa and p.account_code = s.parent_code
    where a.chart_of_accounts_id = v_coa and a.account_code = s.account_code
      and s.parent_code is not null and a.parent_account_id is null;

    with inserted as (
      insert into mfin.service_item (chart_of_accounts_id, item_code, item_name, unit_code, billing_model_code,
                                     default_revenue_account_id, default_cogs_account_id, project_required,
                                     status, created_by, updated_by)
      select v_coa, s.item_code, s.item_name, s.unit_code, s.billing_model_code, rev.id, cogs.id, s.project_required,
             'ACTIVE', v_actor, v_actor
      from mfin.fn_mfin_oob_service_item_spec() s
      join mfin.account rev  on rev.chart_of_accounts_id = v_coa and rev.account_code = s.revenue_code
      join mfin.account cogs on cogs.chart_of_accounts_id = v_coa and cogs.account_code = s.cogs_code
      where not exists (select 1 from mfin.service_item si
                        where si.chart_of_accounts_id = v_coa and upper(si.item_code) = upper(s.item_code))
      returning 1)
    select count(*) into v_n from inserted;
    v_out := v_out || jsonb_build_object('service_items_created', v_n);
  end if;

  with inserted as (
    insert into mfin.payment_term (organization_id, term_code, term_name, due_days, status, created_by, updated_by)
    select p_organization_id, s.term_code, s.term_name, s.due_days, 'ACTIVE', v_actor, v_actor
    from mfin.fn_mfin_oob_payment_term_spec() s
    where not exists (select 1 from mfin.payment_term pt
                      where pt.organization_id = p_organization_id and upper(pt.term_code) = upper(s.term_code))
    returning 1)
  select count(*) into v_n from inserted;
  v_out := v_out || jsonb_build_object('payment_terms_created', v_n);

  insert into admin.code_list (list_code, list_name, status, created_by, updated_by)
  select distinct s.list_code, s.list_name, 'ACTIVE', v_actor, v_actor
  from mfin.fn_mfin_oob_code_value_spec() s
  where not exists (select 1 from admin.code_list cl where upper(cl.list_code) = upper(s.list_code));

  with inserted as (
    insert into admin.code_value (code_list_id, organization_id, value_code, value_label, display_order,
                                  country_id, status, created_by, updated_by)
    select cl.id, p_organization_id, s.value_code, s.value_label, s.display_order,
           case when s.country_code is null then null else v_org.country_id end,
           'ACTIVE', v_actor, v_actor
    from mfin.fn_mfin_oob_code_value_spec() s
    join lateral (select cl.id from admin.code_list cl where upper(cl.list_code) = upper(s.list_code)
                  order by cl.created_at, cl.id limit 1) cl on true
    where (s.country_code is null or s.country_code = v_country)
      and not exists (select 1 from admin.code_value cv
                      where cv.code_list_id = cl.id and cv.organization_id = p_organization_id
                        and upper(cv.value_code) = upper(s.value_code))
    returning 1)
  select count(*) into v_n from inserted;
  v_out := v_out || jsonb_build_object('code_values_created', v_n);

  if not exists (select 1 from mfin.project p
                 where p.organization_id = p_organization_id and p.legal_entity_id = v_le
                   and upper(p.project_code) = 'GENERAL') then
    select pt.id into v_term from mfin.payment_term pt
    where pt.organization_id = p_organization_id and upper(pt.term_code) = 'NET30' and pt.status = 'ACTIVE'
    order by pt.created_at, pt.id limit 1;
    if v_term is null then
      select pt.id into v_term from mfin.payment_term pt
      where pt.organization_id = p_organization_id and pt.status = 'ACTIVE' order by pt.due_days, pt.id limit 1;
    end if;
    insert into mfin.project (organization_id, legal_entity_id, customer_id, project_code, project_name,
                              payment_term_id, billing_currency_code, start_date, status, created_by, updated_by)
    values (p_organization_id, v_le, null, 'GENERAL', 'General', v_term, v_ccy, current_date, 'ACTIVE', v_actor, v_actor);
    v_out := v_out || jsonb_build_object('general_project', 'created');
  else
    v_out := v_out || jsonb_build_object('general_project', 'present');
  end if;

  return v_out || v_fy || jsonb_build_object(
    'organization_id', p_organization_id, 'legal_entity_id', v_le, 'accounting_book_id', v_book,
    'chart_of_accounts_id', v_coa, 'functional_currency', v_ccy, 'country', v_country);
end $$;

create or replace function mfin.fn_mfin_setup_organization()
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_actor uuid := auth.uid(); v_org bigint; v_missing text;
begin
  if v_actor is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;

  select string_agg(code, ', ' order by code) into v_missing
  from (values ('MFIN_ADM_COA'), ('MFIN_ADM_PAYTERM'), ('MFIN_ADM_CODELIST'),
               ('MFIN_ADM_ENTITY'), ('MFIN_ADM_SEQUENCE')) as t(code)
  where not mfin.fn_mfin_has_privilege(v_org, array[t.code], 'CREATE');
  if v_missing is not null then
    raise exception 'You do not have permission to set up MFIN for this organization. Missing CREATE on: %.', v_missing
      using errcode = '42501';
  end if;

  return mfin.fn_mfin_provision_organization_defaults(v_org, v_actor);
end $$;
revoke all on function mfin.fn_mfin_setup_organization(text) from public, anon, authenticated;
drop function if exists mfin.fn_mfin_setup_organization(text);
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then revoke all on function mfin.fn_mfin_setup_organization() from anon; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then grant execute on function mfin.fn_mfin_setup_organization() to authenticated; end if;
end $$;

-- PART D: drop the new functions, then the columns. ⚠️ IRREVERSIBLE DATA NOTE: if fn_mfin_purge_demo_data was ever
-- called, the rows it removed are gone -- this rollback restores the SCHEMA, not purged data. No row anywhere was
-- ever flagged is_demo = true by the forward migration itself (it adds the column at default false only), so a
-- rollback run shortly after applying has nothing to lose beyond whatever a human deliberately flagged and then
-- purged in between -- check for that before rolling back if time has passed.
drop function if exists mfin.fn_mfin_purge_demo_data(bigint);
drop function if exists mfin.fn_mfin_clean_organization_probe(bigint);
alter table mfin.customer   drop column if exists is_demo;
alter table mfin.vendor     drop column if exists is_demo;
alter table mfin.ar_invoice drop column if exists is_demo;
alter table mfin.ap_invoice drop column if exists is_demo;
alter table mfin.receipt    drop column if exists is_demo;
alter table mfin.payment    drop column if exists is_demo;
alter table mfin.project    drop column if exists is_demo;

commit;

notify pgrst, 'reload schema';
