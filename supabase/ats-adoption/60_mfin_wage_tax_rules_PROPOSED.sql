-- PROPOSED -- NOT APPLIED. Addendum items 2 to 5 (file 60): effective-dated state wage-tax rules in mfin, one draft row per place, and the estimate function.
-- Records itself in supabase_migrations.schema_migrations as 20261112271000 (name mfin_wage_tax_rules). Apply AFTER file 59 (20261112270000) and file 54a. The grants are the separate REVIEW file 60g.
--
-- WHAT IT ADDS
--   mfin.wage_tax_rule   country_code, state_code, tax_type (STATE_INCOME_TAX for the US, PROFESSIONAL_TAX for India), method (NONE | FLAT_PERCENT | ELECTED_PERCENT | SLAB_AMOUNT; NULL while a draft is empty),
--                        rate (percent, nullable), allowed_percents (the percentages an employee may elect, for ELECTED_PERCENT), effective_from, status draft | approved, source_note, approved_by/at.
--                        organization_id NULL = a PLATFORM SEED row (written by this file, never edited); a number = that organization's own rule. A rule applies from effective_from until a later-dated rule of the same
--                        place and type. APPROVED ROWS ARE IMMUTABLE (trigger): a change is a new dated row. mfin.tax_rate, tax_regime, tax_jurisdiction and tax_category are NOT used.
--   mfin.wage_tax_slab   from_amount, to_amount (NULL = no upper limit), amount: the fixed tax for a gross inside the band (SLAB_AMOUNT). Frozen with its rule once approved.
--   SEED                 one DRAFT row per place in admin.state (US and India), method NULL, rate NULL; EXCEPT AK, FL, NV, NH, SD, TN (Tennessee), TX, WA and WY, which get method NONE and rate 0, still DRAFT.
--                        No other rate or slab is entered. effective_from of every seed row is 2026-01-01 (a guess: it only decides which row is newest). The seeded rows are listed in the SNAPSHOT/VERIFY output.
--   mfin.fn_wage_tax_rules_list(p_organization_id, p_filters jsonb)             READ on MFIN_PAYROLL_STATUTORY. Own-organization rules plus platform seeds, slabs nested; filters country, status, state.
--   mfin.fn_wage_tax_rule_save(p_organization_id, p_rule_id uuid, p_payload)    CREATE (no id) or UPDATE. Editing a platform seed or an approved row adds a NEW draft row for the organization (copy on write); an
--                                                                              own draft is updated in place. Draft rows may be incomplete.
--   mfin.fn_wage_tax_rule_approve(p_organization_id, p_rule_id)                 APPROVE. Refuses a row that is not an own draft, has no method, a rate where the method needs one, no allowed percents,
--                                                                              no or overlapping slabs, or no source note. Approval is a decision about the rule's content; Workforce computes nothing.
--   mfin.fn_state_tax_estimate(p_employee_id, p_gross, p_as_of)                 READ on MFIN_PAYROLL_STATUTORY or on WFO_HR_EMP_TAX. State = the employee's PRIMARY active address
--                                                                              (wfo_employee_address -> admin.state). Rule = the newest APPROVED rule, else the newest draft; a draft with no method cannot answer.
--                                                                              Returns {ok, reason, verified, method, rate, amount, ...}. reason: NO_STATE | NO_RULE | NO_ELECTION | ELECTION_NOT_ALLOWED | null.
--                                                                              verified = the rule is approved. NOT fn_pay_estimate (that is C14).
-- Errors: 28000, 42501, 23514, P0002.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112271000') then
    raise exception 'WTR_DRIFT: ledger row 20261112271000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112270000') then
    raise exception 'WTR_DRIFT: file 59 (ledger 20261112270000) is not applied; apply it first. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112232000') then
    raise exception 'WTR_DRIFT: file 54a (ledger 20261112232000) is not applied; apply it first. Nothing was changed.';
  end if;
  if to_regclass('mfin.wage_tax_rule') is not null or to_regclass('mfin.wage_tax_slab') is not null then
    raise exception 'WTR_DRIFT: a wage-tax table already exists. Nothing was changed.';
  end if;
  if to_regclass('wfo.wfo_employee_address') is null or to_regclass('admin.state') is null then
    raise exception 'WTR_DRIFT: wfo.wfo_employee_address or admin.state is missing. Nothing was changed.';
  end if;
end $preflight$;

create table mfin.wage_tax_rule (
  rule_id uuid primary key default gen_random_uuid(),
  organization_id bigint references admin.organization (organization_id),
  country_code char(2) not null check (country_code in ('US', 'IN')),
  state_code text not null check (state_code ~ '^[A-Z]{2}$'),
  tax_type text not null check (tax_type in ('STATE_INCOME_TAX', 'PROFESSIONAL_TAX')),
  method text check (method in ('NONE', 'FLAT_PERCENT', 'ELECTED_PERCENT', 'SLAB_AMOUNT')),
  rate numeric(9, 6) check (rate >= 0 and rate <= 100),
  allowed_percents numeric(9, 6)[],
  effective_from date not null,
  status text not null default 'draft' check (status in ('draft', 'approved')),
  source_note text check (source_note is null or char_length(source_note) <= 500),
  approved_by_auth_user_id uuid,
  approved_at timestamptz,
  created_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  updated_at timestamptz not null default now(),
  updated_by_auth_user_id uuid,
  constraint wage_tax_rule_type_chk check ((country_code = 'US' and tax_type = 'STATE_INCOME_TAX') or (country_code = 'IN' and tax_type = 'PROFESSIONAL_TAX')),
  constraint wage_tax_rule_none_chk check (method is distinct from 'NONE' or rate is null or rate = 0),
  constraint wage_tax_rule_approved_chk check (status <> 'approved' or (method is not null and approved_at is not null and organization_id is not null))
);
create unique index ux_wage_tax_rule_key on mfin.wage_tax_rule (coalesce(organization_id, 0), country_code, state_code, tax_type, effective_from);
create index ix_wage_tax_rule_place on mfin.wage_tax_rule (country_code, state_code, tax_type, effective_from);

create table mfin.wage_tax_slab (
  slab_id uuid primary key default gen_random_uuid(),
  rule_id uuid not null references mfin.wage_tax_rule (rule_id) on delete cascade,
  from_amount numeric(14, 2) not null check (from_amount >= 0),
  to_amount numeric(14, 2),
  amount numeric(14, 2) not null check (amount >= 0),
  constraint wage_tax_slab_band_chk check (to_amount is null or to_amount > from_amount)
);
create index ix_wage_tax_slab_rule on mfin.wage_tax_slab (rule_id, from_amount);

alter table mfin.wage_tax_rule enable row level security;
alter table mfin.wage_tax_slab enable row level security;
revoke all on table mfin.wage_tax_rule, mfin.wage_tax_slab from public, anon, authenticated;

create function mfin.fn_wage_tax_rule_freeze()
returns trigger language plpgsql security definer set search_path = mfin, pg_temp as $fn$
begin
  if tg_table_name = 'wage_tax_rule' then
    if old.status = 'approved' then
      raise exception 'An approved tax rule cannot be changed. Add a new dated rule instead.' using errcode = '23514';
    end if;
    if tg_op = 'DELETE' and old.organization_id is null then
      raise exception 'Platform tax rules cannot be deleted.' using errcode = '23514';
    end if;
  else
    if exists (select 1 from mfin.wage_tax_rule r where r.rule_id = coalesce(old.rule_id, new.rule_id) and r.status = 'approved') then
      raise exception 'The slabs of an approved tax rule cannot be changed. Add a new dated rule instead.' using errcode = '23514';
    end if;
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end;
$fn$;
revoke all on function mfin.fn_wage_tax_rule_freeze() from public, anon, authenticated;
create trigger trg_wage_tax_rule_freeze before update or delete on mfin.wage_tax_rule for each row execute function mfin.fn_wage_tax_rule_freeze();
create trigger trg_wage_tax_slab_freeze before update or delete on mfin.wage_tax_slab for each row execute function mfin.fn_wage_tax_rule_freeze();

-- Slab INSERT into an approved rule is refused too (a separate, insert-only check).
create function mfin.fn_wage_tax_slab_insert_guard()
returns trigger language plpgsql security definer set search_path = mfin, pg_temp as $fn$
begin
  if exists (select 1 from mfin.wage_tax_rule r where r.rule_id = new.rule_id and r.status = 'approved') then
    raise exception 'The slabs of an approved tax rule cannot be changed. Add a new dated rule instead.' using errcode = '23514';
  end if;
  return new;
end;
$fn$;
revoke all on function mfin.fn_wage_tax_slab_insert_guard() from public, anon, authenticated;
create trigger trg_wage_tax_slab_insert_guard before insert on mfin.wage_tax_slab for each row execute function mfin.fn_wage_tax_slab_insert_guard();

-- SEED: one draft row per place, platform-owned (organization_id NULL). Only the nine no-wage-tax US states get method NONE and rate 0, still draft.
insert into mfin.wage_tax_rule (organization_id, country_code, state_code, tax_type, method, rate, effective_from, status, source_note)
select null, upper(btrim(c.country_code))::char(2), upper(btrim(s.state_code)),
       case when upper(btrim(c.country_code)) = 'US' then 'STATE_INCOME_TAX' else 'PROFESSIONAL_TAX' end,
       case when upper(btrim(c.country_code)) = 'US' and upper(btrim(s.state_code)) in ('AK', 'FL', 'NV', 'NH', 'SD', 'TN', 'TX', 'WA', 'WY') then 'NONE' end,
       case when upper(btrim(c.country_code)) = 'US' and upper(btrim(s.state_code)) in ('AK', 'FL', 'NV', 'NH', 'SD', 'TN', 'TX', 'WA', 'WY') then 0 end,
       date '2026-01-01', 'draft',
       case when upper(btrim(c.country_code)) = 'US' and upper(btrim(s.state_code)) in ('AK', 'FL', 'NV', 'NH', 'SD', 'TN', 'TX', 'WA', 'WY')
            then 'Platform draft: no state wage tax on the owner''s list. Not verified.' else 'Platform placeholder: no rule entered yet.' end
  from admin.state s join admin.country c on c.country_id = s.country_id
 where upper(btrim(c.country_code)) in ('US', 'IN') and s.state_code ~ '^[A-Za-z]{2}$' and s.status;

-- Helpers -------------------------------------------------------------------------------------------------------------------------------------------------
create function mfin.fn_wage_tax_session(p_organization_id bigint, p_interface text[], p_privilege text, p_what text)
returns void language plpgsql stable security definer set search_path = mfin, admin, pg_temp as $fn$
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, p_interface, p_privilege) then
    raise exception 'You do not have % permission on Taxes and statutory, so you cannot %.', p_privilege, p_what using errcode = '42501';
  end if;
end;
$fn$;
revoke all on function mfin.fn_wage_tax_session(bigint, text[], text, text) from public, anon, authenticated;

create function mfin.fn_wage_tax_rule_json(p_rule mfin.wage_tax_rule)
returns jsonb language sql stable security definer set search_path = mfin, admin, pg_temp as $fn$
  select jsonb_build_object('rule_id', p_rule.rule_id, 'organization_id', p_rule.organization_id, 'is_platform', p_rule.organization_id is null,
    'country_code', p_rule.country_code, 'state_code', p_rule.state_code,
    'state_name', (select s.state_name from admin.state s join admin.country c on c.country_id = s.country_id where upper(btrim(c.country_code)) = p_rule.country_code and upper(btrim(s.state_code)) = p_rule.state_code limit 1),
    'tax_type', p_rule.tax_type, 'method', p_rule.method, 'rate', p_rule.rate, 'allowed_percents', to_jsonb(p_rule.allowed_percents), 'effective_from', p_rule.effective_from,
    'status', p_rule.status, 'source_note', p_rule.source_note, 'approved_at', p_rule.approved_at,
    'slabs', coalesce((select jsonb_agg(jsonb_build_object('from_amount', sl.from_amount, 'to_amount', sl.to_amount, 'amount', sl.amount) order by sl.from_amount)
                         from mfin.wage_tax_slab sl where sl.rule_id = p_rule.rule_id), '[]'::jsonb));
$fn$;
revoke all on function mfin.fn_wage_tax_rule_json(mfin.wage_tax_rule) from public, anon, authenticated;

-- LIST ------------------------------------------------------------------------------------------------------------------------------------------------------
create function mfin.fn_wage_tax_rules_list(p_organization_id bigint, p_filters jsonb default '{}'::jsonb)
returns jsonb language plpgsql stable security definer set search_path = mfin, admin, pg_temp as $fn$
declare v_country text; v_status text; v_state text; v_rows jsonb;
begin
  perform mfin.fn_wage_tax_session(p_organization_id, array['MFIN_PAYROLL_STATUTORY'], 'READ', 'read tax rules');
  v_country := nullif(upper(btrim(coalesce(p_filters ->> 'country', ''))), '');
  v_status  := nullif(lower(btrim(coalesce(p_filters ->> 'status', ''))), '');
  v_state   := nullif(upper(btrim(coalesce(p_filters ->> 'state', ''))), '');
  if v_status is not null and v_status not in ('draft', 'approved') then raise exception 'Filter the status by draft or approved.' using errcode = '23514'; end if;
  select coalesce(jsonb_agg(mfin.fn_wage_tax_rule_json(r) order by r.country_code, r.state_code, r.effective_from desc), '[]'::jsonb) into v_rows
    from mfin.wage_tax_rule r
   where (r.organization_id = p_organization_id or r.organization_id is null)
     and (v_country is null or r.country_code = v_country) and (v_status is null or r.status = v_status) and (v_state is null or r.state_code = v_state);
  return jsonb_build_object('rows', v_rows);
end;
$fn$;

-- SAVE ------------------------------------------------------------------------------------------------------------------------------------------------------
create function mfin.fn_wage_tax_rule_save(p_organization_id bigint, p_rule_id uuid, p_payload jsonb)
returns jsonb language plpgsql security definer set search_path = mfin, admin, pg_temp as $fn$
declare
  v_key text; v_old mfin.wage_tax_rule; v_row mfin.wage_tax_rule; v_country text; v_state text; v_method text; v_rate numeric; v_from date; v_note text;
  v_pcts numeric[]; v_slabs jsonb; v_s jsonb; v_in_place boolean := false;
begin
  perform mfin.fn_wage_tax_session(p_organization_id, array['MFIN_PAYROLL_STATUTORY'], case when p_rule_id is null then 'CREATE' else 'UPDATE' end, 'save tax rules');
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then raise exception 'Send the rule as an object.' using errcode = '23514'; end if;
  for v_key in select jsonb_object_keys(p_payload) loop
    if v_key not in ('country_code', 'state_code', 'method', 'rate', 'allowed_percents', 'effective_from', 'source_note', 'slabs') then
      raise exception 'Unknown field "%".', v_key using errcode = '23514';
    end if;
  end loop;
  if p_rule_id is not null then
    select * into v_old from mfin.wage_tax_rule r where r.rule_id = p_rule_id and (r.organization_id = p_organization_id or r.organization_id is null);
    if not found then raise exception 'That tax rule was not found.' using errcode = 'P0002'; end if;
    v_in_place := v_old.organization_id = p_organization_id and v_old.status = 'draft';
    v_country := v_old.country_code; v_state := v_old.state_code;
  else
    v_country := upper(btrim(coalesce(p_payload ->> 'country_code', ''))); v_state := upper(btrim(coalesce(p_payload ->> 'state_code', '')));
    if v_country not in ('US', 'IN') then raise exception 'Choose the country: US or IN.' using errcode = '23514'; end if;
    if not exists (select 1 from admin.state s join admin.country c on c.country_id = s.country_id where upper(btrim(c.country_code)) = v_country and upper(btrim(s.state_code)) = v_state) then
      raise exception 'Choose a state or union territory from the list.' using errcode = '23514';
    end if;
  end if;
  v_method := nullif(upper(btrim(coalesce(p_payload ->> 'method', case when p_rule_id is not null then v_old.method end, ''))), '');
  if v_method is not null and v_method not in ('NONE', 'FLAT_PERCENT', 'ELECTED_PERCENT', 'SLAB_AMOUNT') then raise exception 'Choose a method: none, flat percent, elected percent or slab amount.' using errcode = '23514'; end if;
  begin
    v_rate := case when p_payload ? 'rate' then nullif(p_payload ->> 'rate', '')::numeric else v_old.rate end;
    v_from := coalesce(nullif(p_payload ->> 'effective_from', '')::date, v_old.effective_from, current_date);
    v_pcts := case when p_payload ? 'allowed_percents' then (select array_agg(x::numeric order by x::numeric) from jsonb_array_elements_text(coalesce(p_payload -> 'allowed_percents', '[]'::jsonb)) x) else v_old.allowed_percents end;
  exception when others then
    raise exception 'The rate and the allowed percents must be numbers and the start must be a date.' using errcode = '23514';
  end;
  v_note := case when p_payload ? 'source_note' then nullif(btrim(p_payload ->> 'source_note'), '') when v_old.organization_id is not null then v_old.source_note end; -- a platform placeholder note is not a source
  v_slabs := case when p_payload ? 'slabs' then coalesce(p_payload -> 'slabs', '[]'::jsonb) else null end;
  if v_rate is not null and (v_rate < 0 or v_rate > 100) then raise exception 'The rate must be between 0 and 100 percent.' using errcode = '23514'; end if;
  if v_pcts is not null and exists (select 1 from unnest(v_pcts) x where x < 0 or x > 100) then raise exception 'Allowed percents must be between 0 and 100.' using errcode = '23514'; end if;
  if v_method = 'NONE' and coalesce(v_rate, 0) <> 0 then raise exception 'A rule with no tax has a rate of 0.' using errcode = '23514'; end if;
  if v_slabs is not null and jsonb_typeof(v_slabs) <> 'array' then raise exception 'Slabs must be a list.' using errcode = '23514'; end if;
  if p_rule_id is not null and not v_in_place and v_from <= v_old.effective_from and v_old.organization_id is not null then
    raise exception 'A replacement rule must start after the rule it replaces (%).', to_char(v_old.effective_from, 'YYYY-MM-DD') using errcode = '23514';
  end if;

  if v_in_place then
    update mfin.wage_tax_rule set method = v_method, rate = v_rate, allowed_percents = v_pcts, effective_from = v_from, source_note = v_note, updated_at = now(), updated_by_auth_user_id = auth.uid()
     where rule_id = p_rule_id returning * into v_row;
    if v_slabs is not null then delete from mfin.wage_tax_slab where rule_id = p_rule_id; end if;
  else
    begin
      insert into mfin.wage_tax_rule (organization_id, country_code, state_code, tax_type, method, rate, allowed_percents, effective_from, source_note, created_by_auth_user_id, updated_by_auth_user_id)
      values (p_organization_id, v_country, v_state, case when v_country = 'US' then 'STATE_INCOME_TAX' else 'PROFESSIONAL_TAX' end, v_method, v_rate, v_pcts, v_from, v_note, auth.uid(), auth.uid())
      returning * into v_row;
    exception when unique_violation then
      raise exception 'Your organization already has a rule for % % starting %. Edit that one or choose another start date.', v_country, v_state, to_char(v_from, 'YYYY-MM-DD') using errcode = '23514';
    end;
    -- A copy keeps the old slabs unless new ones were sent.
    if v_slabs is null and p_rule_id is not null then
      insert into mfin.wage_tax_slab (rule_id, from_amount, to_amount, amount) select v_row.rule_id, from_amount, to_amount, amount from mfin.wage_tax_slab where rule_id = p_rule_id;
    end if;
  end if;
  if v_slabs is not null then
    for v_s in select * from jsonb_array_elements(v_slabs) loop
      begin
        insert into mfin.wage_tax_slab (rule_id, from_amount, to_amount, amount)
        values (v_row.rule_id, (v_s ->> 'from_amount')::numeric, nullif(v_s ->> 'to_amount', '')::numeric, (v_s ->> 'amount')::numeric);
      exception when others then
        raise exception 'Each slab needs a from amount, an optional to amount above it, and an amount, all numbers of 0 or more.' using errcode = '23514';
      end;
    end loop;
  end if;
  return mfin.fn_wage_tax_rule_json(v_row);
end;
$fn$;

-- APPROVE ---------------------------------------------------------------------------------------------------------------------------------------------------
create function mfin.fn_wage_tax_rule_approve(p_organization_id bigint, p_rule_id uuid)
returns jsonb language plpgsql security definer set search_path = mfin, admin, pg_temp as $fn$
declare v_r mfin.wage_tax_rule; v_n integer; v_bad boolean;
begin
  perform mfin.fn_wage_tax_session(p_organization_id, array['MFIN_PAYROLL_STATUTORY'], 'APPROVE', 'approve tax rules');
  select * into v_r from mfin.wage_tax_rule r where r.rule_id = p_rule_id and r.organization_id = p_organization_id for update;
  if not found then raise exception 'That tax rule was not found. Platform rules are approved by saving your own copy first.' using errcode = 'P0002'; end if;
  if v_r.status = 'approved' then raise exception 'That rule is already approved.' using errcode = '23514'; end if;
  if v_r.method is null then raise exception 'Choose the method before approving.' using errcode = '23514'; end if;
  if v_r.source_note is null then raise exception 'Say where the rule comes from (a notice, a statute, an accountant) before approving.' using errcode = '23514'; end if;
  if v_r.method = 'FLAT_PERCENT' and v_r.rate is null then raise exception 'A flat percent rule needs a rate.' using errcode = '23514'; end if;
  if v_r.method = 'ELECTED_PERCENT' and coalesce(cardinality(v_r.allowed_percents), 0) = 0 then raise exception 'An elected percent rule needs the percentages an employee may choose.' using errcode = '23514'; end if;
  if v_r.method = 'SLAB_AMOUNT' then
    select count(*) into v_n from mfin.wage_tax_slab where rule_id = v_r.rule_id;
    if v_n = 0 then raise exception 'A slab rule needs at least one slab.' using errcode = '23514'; end if;
    select exists (select 1 from (select to_amount, lead(from_amount) over (order by from_amount) nxt from mfin.wage_tax_slab where rule_id = v_r.rule_id) x
                    where x.nxt is not null and (x.to_amount is null or x.to_amount >= x.nxt)) into v_bad;
    if v_bad then raise exception 'The slabs overlap or leave an open-ended band before another. Fix the bands before approving.' using errcode = '23514'; end if;
  end if;
  update mfin.wage_tax_rule set status = 'approved', approved_by_auth_user_id = auth.uid(), approved_at = now(), updated_at = now(), updated_by_auth_user_id = auth.uid() where rule_id = v_r.rule_id returning * into v_r;
  return mfin.fn_wage_tax_rule_json(v_r);
end;
$fn$;

-- ESTIMATE --------------------------------------------------------------------------------------------------------------------------------------------------
create function mfin.fn_state_tax_estimate(p_employee_id uuid, p_gross numeric, p_as_of date default current_date)
returns jsonb language plpgsql stable security definer set search_path = mfin, admin, wfo, pg_temp as $fn$
declare
  v_org bigint; v_sid bigint; v_cc text; v_sc text; v_sname text; v_type text; v_r mfin.wage_tax_rule; v_amt numeric; v_pct numeric; v_found boolean;
  v_base jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then raise exception 'No active account was found for the current session.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'Your session requires a password change before continuing.' using errcode = '28000'; end if;
  select e.organization_id into v_org from wfo.wfo_employee e where e.employee_id = p_employee_id;
  if not found or v_org is distinct from admin.fn_caller_organization_id() then raise exception 'That record is not in your active organization.' using errcode = '42501'; end if;
  if not (admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_STATUTORY'], 'READ') or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_TAX'], 'READ')) then
    raise exception 'You do not have READ permission on tax rules.' using errcode = '42501';
  end if;
  if p_gross is null or p_gross < 0 then raise exception 'Enter a gross amount of 0 or more.' using errcode = '23514'; end if;
  p_as_of := coalesce(p_as_of, current_date);
  v_base := jsonb_build_object('employee_id', p_employee_id, 'as_of', p_as_of, 'gross', p_gross);

  select a.state_id into v_sid from wfo.wfo_employee_address a where a.employee_id = p_employee_id and a.organization_id = v_org and a.is_primary and a.status and a.state_id is not null
   order by a.updated_at desc nulls last, a.created_at desc limit 1;
  if v_sid is null then return v_base || jsonb_build_object('ok', false, 'reason', 'NO_STATE', 'verified', false); end if;
  select upper(btrim(c.country_code)), upper(btrim(s.state_code)), s.state_name into v_cc, v_sc, v_sname from admin.state s join admin.country c on c.country_id = s.country_id where s.state_id = v_sid;
  if v_cc not in ('US', 'IN') then return v_base || jsonb_build_object('ok', false, 'reason', 'NO_RULE', 'state_code', v_sc, 'state_name', v_sname, 'country_code', v_cc, 'verified', false); end if;
  v_type := case when v_cc = 'US' then 'STATE_INCOME_TAX' else 'PROFESSIONAL_TAX' end;
  v_base := v_base || jsonb_build_object('state_code', v_sc, 'state_name', v_sname, 'country_code', v_cc, 'tax_type', v_type);

  select * into v_r from mfin.wage_tax_rule r
   where r.country_code = v_cc and r.state_code = v_sc and r.tax_type = v_type and r.effective_from <= p_as_of and (r.organization_id = v_org or r.organization_id is null)
   order by (r.status = 'approved') desc, (r.organization_id is not null) desc, r.effective_from desc, r.created_at desc limit 1;
  v_found := found;
  if not v_found or v_r.method is null then
    return v_base || jsonb_build_object('ok', false, 'reason', 'NO_RULE', 'verified', false, 'rule_status', case when v_found then 'draft_empty' end);
  end if;
  v_base := v_base || jsonb_build_object('rule_id', v_r.rule_id, 'rule_status', v_r.status, 'verified', v_r.status = 'approved', 'method', v_r.method, 'rate', v_r.rate, 'source_note', v_r.source_note, 'effective_from', v_r.effective_from);

  if v_r.method = 'NONE' then v_amt := 0;
  elsif v_r.method = 'FLAT_PERCENT' then
    if v_r.rate is null then return v_base || jsonb_build_object('ok', false, 'reason', 'NO_RULE'); end if;
    v_amt := p_gross * v_r.rate / 100;
  elsif v_r.method = 'ELECTED_PERCENT' then
    select t.state_election_percent into v_pct from wfo.wfo_employee_tax_profile t
     where t.employee_id = p_employee_id and t.status and t.country_code = 'US' and t.state_code = v_sc and t.effective_from <= p_as_of and (t.effective_to is null or t.effective_to >= p_as_of)
     order by t.effective_from desc limit 1;
    if v_pct is null then return v_base || jsonb_build_object('ok', false, 'reason', 'NO_ELECTION'); end if;
    if coalesce(cardinality(v_r.allowed_percents), 0) > 0 and not (v_pct = any (v_r.allowed_percents)) then
      return v_base || jsonb_build_object('ok', false, 'reason', 'ELECTION_NOT_ALLOWED', 'election_percent', v_pct);
    end if;
    v_amt := p_gross * v_pct / 100;
    v_base := v_base || jsonb_build_object('election_percent', v_pct);
  else
    select sl.amount into v_amt from mfin.wage_tax_slab sl where sl.rule_id = v_r.rule_id and p_gross >= sl.from_amount and (sl.to_amount is null or p_gross <= sl.to_amount) order by sl.from_amount desc limit 1;
    if v_amt is null then return v_base || jsonb_build_object('ok', false, 'reason', 'NO_RULE'); end if;
  end if;
  return v_base || jsonb_build_object('ok', true, 'reason', null, 'amount', round(v_amt, 2));
end;
$fn$;

revoke all on function mfin.fn_wage_tax_rules_list(bigint, jsonb), mfin.fn_wage_tax_rule_save(bigint, uuid, jsonb), mfin.fn_wage_tax_rule_approve(bigint, uuid), mfin.fn_state_tax_estimate(uuid, numeric, date) from public, anon;
grant execute on function mfin.fn_wage_tax_rules_list(bigint, jsonb), mfin.fn_wage_tax_rule_save(bigint, uuid, jsonb), mfin.fn_wage_tax_rule_approve(bigint, uuid), mfin.fn_state_tax_estimate(uuid, numeric, date) to authenticated, service_role;

do $postcheck$
begin
  if (select count(*) from mfin.wage_tax_rule where organization_id is null) <> (select count(*) from admin.state s join admin.country c on c.country_id = s.country_id where upper(btrim(c.country_code)) in ('US', 'IN') and s.state_code ~ '^[A-Za-z]{2}$' and s.status) then
    raise exception 'WTR_POSTCHECK: the seed does not have one row per place. Rolling back.';
  end if;
  if (select count(*) from mfin.wage_tax_rule where method is not null or rate is not null or status <> 'draft') <> (select count(*) from mfin.wage_tax_rule where method = 'NONE' and rate = 0 and status = 'draft') then
    raise exception 'WTR_POSTCHECK: a seed row carries a rate, slab or approval it should not. Rolling back.';
  end if;
  if (select count(*) from mfin.wage_tax_slab) <> 0 then raise exception 'WTR_POSTCHECK: a slab was seeded. Rolling back.'; end if;
  if has_function_privilege('anon', 'mfin.fn_state_tax_estimate(uuid,numeric,date)', 'execute') or has_table_privilege('authenticated', 'mfin.wage_tax_rule', 'select') then
    raise exception 'WTR_POSTCHECK: anon can execute the estimate or users can read the table directly. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112271000', 'mfin_wage_tax_rules');

commit;
