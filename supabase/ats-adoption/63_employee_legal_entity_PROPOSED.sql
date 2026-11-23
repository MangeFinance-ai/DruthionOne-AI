-- PROPOSED -- NOT APPLIED. Round 3, item 3b (file 63): a way to set an employee's legal entity, and the list of entities to choose from.
-- Records itself in supabase_migrations.schema_migrations as 20261112275000 (name employee_legal_entity). Apply AFTER file 41 (which adds wfo_employee.legal_entity_uuid and its guards).
-- After file 41 nothing could write that column: the employee edit function does not know it. This file adds the two functions and NOTHING ELSE (no table, no grant to a role).
--   wfo.fn_org_legal_entities(p_organization_id bigint) returns jsonb       {rows: [{id, code, name, currency_code}]}, the organization's ACTIVE legal entities. Interface WFO_HR_EMPLOYEE, privilege READ.
--   wfo.fn_set_employee_legal_entity(p_employee_id uuid, p_legal_entity_id uuid) returns jsonb   Interface WFO_HR_EMPLOYEE, privilege UPDATE (the privilege that already lets HR edit an employee). NULL clears the entity.
--     * refuses your own record (42501), another organization (42501), an entity of another organization or an inactive one (23514, the same sentence as the file 41 guard);
--     * the CURRENCY GUARD: if the person has pay in force in a currency other than the entity's functional currency it refuses with file 43's sentence
--       "<Name>'s pay is set in <X>, but <entity> pays in <Y>. Change the pay currency or move <Name> to the right legal entity." (23514). Nothing is converted or changed;
--     * the write itself fires file 41's trigger (entity belongs to the organization), so the rule lives in one place too.
-- A NULL entity stays legal everywhere ("not assigned yet"); this function is how it gets assigned. No bulk path is added: the screen is one person at a time.
-- Errors: 28000, 42501, 23514, P0002.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112275000') then
    raise exception 'EMPENT_DRIFT: ledger row 20261112275000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112100000') then
    raise exception 'EMPENT_DRIFT: file 41 (ledger 20261112100000) is not applied; apply it first. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'legal_entity_uuid') then
    raise exception 'EMPENT_DRIFT: wfo_employee.legal_entity_uuid is missing. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_set_employee_legal_entity(uuid,uuid)') is not null or to_regprocedure('wfo.fn_org_legal_entities(bigint)') is not null then
    raise exception 'EMPENT_DRIFT: one of the functions already exists. Nothing was changed.';
  end if;
end $preflight$;

create function wfo.fn_org_legal_entities(p_organization_id bigint) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'mfin', 'admin', 'pg_temp' as $f$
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMPLOYEE'], 'READ') then
    raise exception 'You do not have READ permission on Employees.' using errcode = '42501';
  end if;
  return jsonb_build_object('rows', coalesce((select jsonb_agg(jsonb_build_object('id', le.id, 'code', le.legal_entity_code, 'name', le.legal_name, 'currency_code', btrim(le.functional_currency_code))
                                                              order by le.legal_entity_code)
                                               from mfin.legal_entity le where le.organization_id = p_organization_id and upper(le.status) = 'ACTIVE'), '[]'::jsonb));
end
$f$;

create function wfo.fn_set_employee_legal_entity(p_employee_id uuid, p_legal_entity_id uuid) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'mfin', 'admin', 'pg_temp' as $f$
declare v_org bigint; v_login uuid; v_first text; v_le mfin.legal_entity; v_pay record;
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
  select e.organization_id, e.auth_user_id, e.first_name into v_org, v_login, v_first from wfo.wfo_employee e where e.employee_id = p_employee_id;
  if not found or v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if v_login is not null and v_login = auth.uid() then
    raise exception 'You cannot change your own legal entity. Ask another HR admin or organization admin.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE'], 'UPDATE') then
    raise exception 'You do not have UPDATE permission on Employees.' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('employee_entity:' || p_employee_id::text, 0));
  if p_legal_entity_id is not null then
    select * into v_le from mfin.legal_entity le where le.id = p_legal_entity_id and le.organization_id = v_org;
    if not found or upper(v_le.status) <> 'ACTIVE' then
      raise exception 'That legal entity belongs to another organization or is not active.' using errcode = '23514';
    end if;
    -- The currency guard of file 43, applied to the pay already in force: a different currency stops the move; nothing is changed or converted.
    select c.currency_code into v_pay from wfo.wfo_employee_compensation c
     where c.employee_id = p_employee_id and c.status and c.effective_from <= current_date and (c.effective_to is null or c.effective_to >= current_date)
       and nullif(btrim(c.currency_code), '') is not null and btrim(c.currency_code) <> btrim(v_le.functional_currency_code) order by c.effective_from desc limit 1;
    if found then
      raise exception '%''s pay is set in %, but % pays in %. Change the pay currency or move % to the right legal entity.',
        coalesce(v_first, 'This person'), btrim(v_pay.currency_code), v_le.legal_entity_code, btrim(v_le.functional_currency_code), coalesce(v_first, 'them') using errcode = '23514';
    end if;
  end if;
  update wfo.wfo_employee set legal_entity_uuid = p_legal_entity_id, updated_at = now() where employee_id = p_employee_id;
  return jsonb_build_object('employee_id', p_employee_id, 'legal_entity', case when v_le.id is null then null else
    jsonb_build_object('id', v_le.id, 'code', v_le.legal_entity_code, 'name', v_le.legal_name, 'currency_code', btrim(v_le.functional_currency_code)) end);
end
$f$;

revoke all on function wfo.fn_org_legal_entities(bigint), wfo.fn_set_employee_legal_entity(uuid, uuid) from public, anon;
grant execute on function wfo.fn_org_legal_entities(bigint), wfo.fn_set_employee_legal_entity(uuid, uuid) to authenticated, service_role;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_set_employee_legal_entity(uuid,uuid)', 'execute') or has_function_privilege('anon', 'wfo.fn_org_legal_entities(bigint)', 'execute') then
    raise exception 'EMPENT_POSTCHECK: anon can execute a function. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112275000', 'employee_legal_entity');

commit;
