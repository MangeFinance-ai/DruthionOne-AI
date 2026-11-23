-- 20261106131000 — Employee field rules enforced by the database (DEF-01/02/04/05/07). PROPOSED, NOT APPLIED.
--
-- Owner decisions (2026-11-06): phones are exactly 10 digits; postal code is 5 digits (US) or 6 digits (India); nationality is
-- letters only; date of birth is in the past and at least 10 years ago; the city must belong to the address's country.
-- The screens already enforce these (commit 6967ac4). Hidden UI is not security, so this repeats them in the database.
--
-- HOW: BEFORE INSERT OR UPDATE triggers on the four tables, instead of editing fn_provision_employee / fn_update_employee /
-- fn_update_my_profile one by one. A trigger covers every writer (Add employee, Edit employee, My Profile, HR, future paths)
-- and leaves the applied function bodies untouched. Each check runs ONLY when its value is new or changed, so existing rows
-- in an old format never block an unrelated edit (for example changing a title does not fail on an old "+1 (555) ..." phone).
--   wfo_employee.work_phone                    -> 10 digits
--   wfo_employee_personal.personal_phone       -> 10 digits
--   wfo_employee_personal.nationality          -> letters and spaces only
--   wfo_employee_personal.date_of_birth        -> on or before today minus 10 years
--   wfo_employee_contact.contact_value         -> 10 digits when contact_type = 'PHONE'
--   wfo_employee_address.postal_code           -> 6 digits for India, 5 digits for the US (other countries: unchanged)
--   wfo_employee_address.city_name             -> must be an active city of that country, when that country has cities listed;
--                                                 state_id is filled from the matched city when it was empty.
-- Empty values (null or blank) are allowed: optional fields can be filled later.
-- Errors use errcode 23514 and say which field is wrong, so the screen can show them.
-- Rollback: rollbacks/20261106131000_..._rollback.sql.  Verify: 20261106131000_..._VERIFY.sql.  Test: tests/employee_field_checks_pglite.mjs.

begin;

do $pre$
declare
  v_missing text := '';
  v_spec text[][] := array[
    ['wfo_employee', 'work_phone'],
    ['wfo_employee_personal', 'personal_phone,nationality,date_of_birth'],
    ['wfo_employee_contact', 'contact_type,contact_value'],
    ['wfo_employee_address', 'city_name,postal_code,country_id,state_id']
  ];
  i int; c text;
begin
  for i in 1 .. array_length(v_spec, 1) loop
    foreach c in array string_to_array(v_spec[i][2], ',') loop
      if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = v_spec[i][1] and column_name = c) then
        v_missing := v_missing || ' wfo.' || v_spec[i][1] || '.' || c;
      end if;
    end loop;
  end loop;
  if to_regclass('admin.country') is null or to_regclass('admin.state') is null or to_regclass('admin.city') is null then
    v_missing := v_missing || ' admin.country/state/city';
  end if;
  if v_missing <> '' then
    raise exception 'EMPLOYEE_FIELD_CHECKS_DRIFT: missing%. Nothing was changed.', v_missing;
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'wfo' and p.proname = 'fn_wfo_employee_field_checks') then
    raise exception 'EMPLOYEE_FIELD_CHECKS_ALREADY_APPLIED: wfo.fn_wfo_employee_field_checks exists. Nothing was changed.';
  end if;
end $pre$;

create function wfo.fn_wfo_employee_field_checks()
returns trigger
language plpgsql
security definer
set search_path = wfo, admin, pg_temp
as $$
declare
  v_is_insert boolean := tg_op = 'INSERT';
  v_code text;
  v_name text;
  v_state bigint;
  v_has_cities boolean;
  v_postal_len int;
begin
  if tg_table_name = 'wfo_employee' then
    if nullif(btrim(coalesce(new.work_phone, '')), '') is not null and (v_is_insert or new.work_phone is distinct from old.work_phone)
       and new.work_phone !~ '^[0-9]{10}$' then
      raise exception 'Work phone must be exactly 10 digits.' using errcode = '23514', hint = 'work_phone';
    end if;

  elsif tg_table_name = 'wfo_employee_personal' then
    if nullif(btrim(coalesce(new.personal_phone, '')), '') is not null and (v_is_insert or new.personal_phone is distinct from old.personal_phone)
       and new.personal_phone !~ '^[0-9]{10}$' then
      raise exception 'Personal phone must be exactly 10 digits.' using errcode = '23514', hint = 'personal_phone';
    end if;
    if nullif(btrim(coalesce(new.nationality, '')), '') is not null and (v_is_insert or new.nationality is distinct from old.nationality)
       and new.nationality !~ '^[[:alpha:]][[:alpha:] ]*$' then
      raise exception 'Nationality can contain letters only.' using errcode = '23514', hint = 'nationality';
    end if;
    if new.date_of_birth is not null and (v_is_insert or new.date_of_birth is distinct from old.date_of_birth)
       and new.date_of_birth > (current_date - interval '10 years')::date then
      raise exception 'Date of birth must be at least 10 years ago.' using errcode = '23514', hint = 'date_of_birth';
    end if;

  elsif tg_table_name = 'wfo_employee_contact' then
    if upper(coalesce(new.contact_type, '')) = 'PHONE' and nullif(btrim(coalesce(new.contact_value, '')), '') is not null
       and (v_is_insert or new.contact_value is distinct from old.contact_value or new.contact_type is distinct from old.contact_type)
       and new.contact_value !~ '^[0-9]{10}$' then
      raise exception 'Phone numbers must be exactly 10 digits.' using errcode = '23514', hint = 'contact_value';
    end if;

  elsif tg_table_name = 'wfo_employee_address' then
    select upper(c.country_code), upper(c.country_name) into v_code, v_name from admin.country c where c.country_id = new.country_id;
    v_postal_len := case when v_code in ('IN', 'IND') or v_name = 'INDIA' then 6
                         when v_code in ('US', 'USA') or v_name in ('UNITED STATES', 'UNITED STATES OF AMERICA') then 5 end;
    if v_postal_len is not null and nullif(btrim(coalesce(new.postal_code, '')), '') is not null
       and (v_is_insert or new.postal_code is distinct from old.postal_code or new.country_id is distinct from old.country_id)
       and new.postal_code !~ ('^[0-9]{' || v_postal_len || '}$') then
      raise exception 'Postal code must be exactly % digits for this country.', v_postal_len using errcode = '23514', hint = 'postal_code';
    end if;
    if nullif(btrim(coalesce(new.city_name, '')), '') is not null
       and (v_is_insert or new.city_name is distinct from old.city_name or new.country_id is distinct from old.country_id) then
      select exists (select 1 from admin.city ci join admin.state s on s.state_id = ci.state_id
                      where s.country_id = new.country_id and ci.status and s.status) into v_has_cities;
      if v_has_cities then
        select s.state_id into v_state
          from admin.city ci join admin.state s on s.state_id = ci.state_id
         where s.country_id = new.country_id and ci.status and s.status and lower(btrim(ci.city_name)) = lower(btrim(new.city_name))
         order by (s.state_id = new.state_id) desc nulls last, s.state_id
         limit 1;
        if v_state is null then
          raise exception 'City "%" is not a city of the selected country.', btrim(new.city_name) using errcode = '23514', hint = 'city_name';
        end if;
        if new.state_id is null then new.state_id := v_state; end if;
      end if;
    end if;
  end if;
  return new;
end;
$$;
revoke all on function wfo.fn_wfo_employee_field_checks() from public, anon, authenticated;

create trigger trg_wfo_employee_field_checks before insert or update of work_phone on wfo.wfo_employee
  for each row execute function wfo.fn_wfo_employee_field_checks();
create trigger trg_wfo_employee_personal_field_checks before insert or update of personal_phone, nationality, date_of_birth on wfo.wfo_employee_personal
  for each row execute function wfo.fn_wfo_employee_field_checks();
create trigger trg_wfo_employee_contact_field_checks before insert or update of contact_type, contact_value on wfo.wfo_employee_contact
  for each row execute function wfo.fn_wfo_employee_field_checks();
create trigger trg_wfo_employee_address_field_checks before insert or update of city_name, postal_code, country_id, state_id on wfo.wfo_employee_address
  for each row execute function wfo.fn_wfo_employee_field_checks();

do $post$
begin
  if (select count(*) from pg_trigger where not tgisinternal and tgname in ('trg_wfo_employee_field_checks', 'trg_wfo_employee_personal_field_checks',
        'trg_wfo_employee_contact_field_checks', 'trg_wfo_employee_address_field_checks')) <> 4 then
    raise exception 'EMPLOYEE_FIELD_CHECKS_POSTCHECK: expected 4 triggers. Rolled back.';
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_wfo_employee_field_checks()', 'EXECUTE') or has_function_privilege('anon', 'wfo.fn_wfo_employee_field_checks()', 'EXECUTE') then
    raise exception 'EMPLOYEE_FIELD_CHECKS_POSTCHECK: the trigger function is callable by a client role. Rolled back.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;
