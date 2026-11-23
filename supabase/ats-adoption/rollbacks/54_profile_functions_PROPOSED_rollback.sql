-- ROLLBACK for file 54 (profile_functions, ledger 20261112230000). PROPOSED, NOT APPLIED.
-- Restores fn_wfo_set_employee_compensation and fn_wfo_employee_pay_status to their file-27 bodies (md5 94706d19e087a09a462b494f5964ec9a and 9612a7e0507a0a31eeae687a82a8ec91) and drops the functions file 54 created.
-- It REFUSES to run (and changes nothing) if either replaced function is no longer the body file 54 installed (something replaced it since). It touches no data.
-- Run it AFTER rolling back file 56 and BEFORE rolling back files 43, 42 and 41.

begin;

do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112230000') then
    raise exception 'C17_ROLLBACK_DRIFT: ledger row 20261112230000 is not there; file 54 is not applied. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_set_employee_compensation(uuid,date,text,jsonb)')) is distinct from '4673961281f498b83f8fbd7d53d7ebba' then
    raise exception 'C17_ROLLBACK_DRIFT: fn_wfo_set_employee_compensation is not the routed body file 54 installed. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_employee_pay_status(bigint)')) is distinct from '1bb774a0adab31b09a53fdb4ddf633d8' then
    raise exception 'C17_ROLLBACK_DRIFT: fn_wfo_employee_pay_status is not the body file 54 installed. Nothing was changed.';
  end if;
end $preflight$;

create or replace function wfo.fn_wfo_set_employee_compensation(p_employee_id uuid, p_effective_from date, p_reason text, p_lines jsonb) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org      bigint;
  v_login    uuid;
  v_reason   text := nullif(btrim(coalesce(p_reason, '')), '');
  v_currency text;
  v_line     jsonb;
  v_type     text;
  v_amount   numeric;
  v_seen     text[] := '{}';
  v_open     wfo.wfo_employee_compensation;
  v_added    integer := 0;
  v_closed   integer := 0;
  v_gross    numeric;
  v_allowed  constant text[] := array['basic', 'hra', 'transport_allowance', 'other_allowance', 'wellbeing_subsidy', 'bonus'];
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if admin.fn_caller_organization_id() is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  select e.organization_id, e.auth_user_id into v_org, v_login from wfo.wfo_employee e where e.employee_id = p_employee_id;
  if not found or v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if v_login is not null and v_login = auth.uid() then
    raise exception 'You cannot change your own pay details. Ask another HR admin or organization admin.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_COMPENSATION'], 'CREATE')
     or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_COMPENSATION'], 'UPDATE') then
    raise exception 'You do not have permission to change compensation.' using errcode = '42501';
  end if;

  if p_effective_from is null then raise exception 'Choose the date the new pay starts.' using errcode = '23514'; end if;
  if v_reason is null then raise exception 'Enter a reason for the change.' using errcode = '23514'; end if;
  if char_length(v_reason) > 500 then raise exception 'The reason is too long (500 characters at most).' using errcode = '23514'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Enter at least one pay component.' using errcode = '23514';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('employee_comp:' || p_employee_id::text, 0));
  select coalesce(nullif(btrim(o.currency_code), ''), 'USD') into v_currency from admin.organization o where o.organization_id = v_org;
  v_currency := coalesce(v_currency, 'USD');

  -- Validate every line before writing anything (the function is one transaction anyway; this gives a clean message first).
  for v_line in select * from jsonb_array_elements(p_lines) loop
    if jsonb_typeof(v_line) <> 'object' or jsonb_typeof(v_line -> 'amount') is distinct from 'number' then
      raise exception 'Each pay line needs a component and a numeric amount.' using errcode = '23514';
    end if;
    v_type := lower(btrim(coalesce(v_line ->> 'compensation_type', '')));
    v_amount := (v_line ->> 'amount')::numeric;
    if not (v_type = any (v_allowed)) then raise exception 'Unknown pay component "%".', v_type using errcode = '23514'; end if;
    if v_type = any (v_seen) then raise exception 'The component "%" appears twice.', v_type using errcode = '23514'; end if;
    if v_amount < 0 or v_amount > 99999999 then raise exception 'Amounts must be between 0 and 99,999,999.' using errcode = '23514'; end if;
    v_seen := array_append(v_seen, v_type);
    if exists (select 1 from wfo.wfo_employee_compensation c
               where c.employee_id = p_employee_id and c.compensation_type = v_type and c.status and c.effective_to is null and c.effective_from >= p_effective_from) then
      raise exception 'Choose a date after the current pay starts.' using errcode = '23514';
    end if;
  end loop;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_type := lower(btrim(v_line ->> 'compensation_type'));
    v_amount := (v_line ->> 'amount')::numeric;
    select * into v_open from wfo.wfo_employee_compensation c
    where c.employee_id = p_employee_id and c.compensation_type = v_type and c.status and c.effective_to is null
    order by c.effective_from desc limit 1;
    if found and v_open.amount = v_amount then continue; end if;   -- nothing to change
    if found then
      update wfo.wfo_employee_compensation set effective_to = p_effective_from - 1, updated_at = now(), updated_by_auth_user_id = auth.uid()
      where employee_compensation_id = v_open.employee_compensation_id;
      v_closed := v_closed + 1;
    end if;
    if v_amount > 0 then
      insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason, status,
                                                 created_by_auth_user_id, updated_by_auth_user_id)
      values (v_org, p_employee_id, v_type, v_amount, v_currency, p_effective_from, v_reason, true, auth.uid(), auth.uid());
      v_added := v_added + 1;
    end if;
  end loop;

  select coalesce(sum(c.amount), 0) into v_gross from wfo.wfo_employee_compensation c
  where c.employee_id = p_employee_id and c.status and c.effective_from <= p_effective_from and (c.effective_to is null or c.effective_to >= p_effective_from);

  return jsonb_build_object('employee_id', p_employee_id, 'effective_from', p_effective_from, 'rows_closed', v_closed, 'rows_added', v_added,
    'gross_monthly', v_gross, 'currency_code', v_currency);
end
$f$;
revoke all on function wfo.fn_wfo_set_employee_compensation(uuid, date, text, jsonb) from public, anon;
grant execute on function wfo.fn_wfo_set_employee_compensation(uuid, date, text, jsonb) to authenticated;

create or replace function wfo.fn_wfo_employee_pay_status(p_organization_id bigint)
returns table (employee_id uuid, employee_number text, display_name text, department_name text, has_pay boolean, gross_monthly numeric, currency_code text,
               has_bank boolean, bank_last4 text, has_tax boolean, tax_regime text, pan_last4 text, is_self boolean)
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_currency text;
  v_bank boolean;
  v_tax boolean;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_COMPENSATION'], 'READ') then
    raise exception 'You do not have READ permission on Compensation.' using errcode = '42501';
  end if;
  v_bank := admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_BANK'], 'READ');
  v_tax  := admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_TAX'], 'READ');
  select coalesce(nullif(btrim(o.currency_code), ''), 'USD') into v_currency from admin.organization o where o.organization_id = p_organization_id;
  v_currency := coalesce(v_currency, 'USD');

  return query
  select e.employee_id, e.employee_number, btrim(e.first_name || ' ' || e.last_name), d.department_name,
         coalesce(pay.has_pay, false), coalesce(pay.gross, 0), v_currency,
         case when v_bank then b.bank_account_id is not null else null end,
         case when v_bank then b.account_last4 else null end,
         case when v_tax then t.tax_profile_id is not null else null end,
         case when v_tax then t.tax_regime else null end,
         case when v_tax then t.pan_last4 else null end,
         (e.auth_user_id is not null and e.auth_user_id = auth.uid())
  from wfo.wfo_employee e
  left join wfo.wfo_department d on d.department_id = e.department_id
  left join lateral (select bool_or(c.amount > 0) as has_pay, sum(c.amount) as gross
                     from wfo.wfo_employee_compensation c
                     where c.employee_id = e.employee_id and c.status and c.effective_from <= current_date and (c.effective_to is null or c.effective_to >= current_date)) pay on true
  left join wfo.wfo_employee_bank_account b on b.employee_id = e.employee_id and b.status
  left join wfo.wfo_employee_tax_profile t on t.employee_id = e.employee_id and t.status
  where e.organization_id = p_organization_id and e.employment_status = 'active'
  order by e.employee_number;
end
$f$;
revoke all on function wfo.fn_wfo_employee_pay_status(bigint) from public, anon;
grant execute on function wfo.fn_wfo_employee_pay_status(bigint) to authenticated;

drop function wfo.fn_employee_benefits_summary(bigint, uuid);
drop function wfo.fn_compensation_dashboard(bigint, uuid);
drop function wfo.fn_employee_compensation_history(bigint, uuid);
drop function wfo.fn_employee_compensation_get(bigint, uuid, date);
drop function wfo.fn_employee_compensation_save(bigint, uuid, jsonb, date, text);
drop function wfo.fn_profile_completion(bigint, uuid);
drop function wfo.fn_wfo_current_pay_lines(uuid, date);

do $postcheck$
begin
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_set_employee_compensation(uuid,date,text,jsonb)')) is distinct from '94706d19e087a09a462b494f5964ec9a'
     or (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_employee_pay_status(bigint)')) is distinct from '9612a7e0507a0a31eeae687a82a8ec91'
     or to_regprocedure('wfo.fn_employee_benefits_summary(bigint,uuid)') is not null then
    raise exception 'C17_ROLLBACK_POSTCHECK: the functions are not back to their file-27 state. Rolling back this rollback.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112230000';

commit;
