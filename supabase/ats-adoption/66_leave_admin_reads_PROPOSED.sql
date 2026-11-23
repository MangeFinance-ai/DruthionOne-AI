-- PROPOSED -- NOT APPLIED. Round 4, item E (file 66): two read functions for Leave Administration and the HR Leave tab.
-- Records itself in supabase_migrations.schema_migrations as 20261112278000 (name leave_admin_reads). Apply AFTER file 65 (it reads requires_approval and file 64's wfo.fn_leave_balance_rows). Creates two functions and nothing else.
--   wfo.fn_leave_admin_balances(p_year, p_entity, p_type, p_search) returns jsonb {year, rows:[{employee_id, employee_number, name, legal_entity_id, legal_entity_code, leave_type_id, leave_type_code, leave_type_name,
--        requires_approval, has_policy, allow_negative, entitled, used, pending, balance, available}]}   One row per ACTIVE employee and ACTIVE leave type. Computed by fn_leave_balance_rows (file 64), the same arithmetic
--        fn_leave_resolve_request uses (the policy's entitlement counts until a ledger ENTITLEMENT row exists), so the screen and the resolver cannot disagree. has_policy = false -> the screen says "No policy applies".
--   wfo.fn_leave_admin_adjustments(p_year, p_entity, p_type, p_employee, p_limit, p_offset) returns jsonb {total, rows:[{ledger_entry_id, created_at, employee_id, name, leave_type_id, leave_type_name, leave_year, entry_type, amount, reason, leave_request_id, created_by}]}
--        Every ledger entry including USAGE and USAGE_REVERSAL, newest first. p_limit is capped at 200.
-- Both: SECURITY DEFINER, interface WFO_HR_LEAVE, privilege READ, the caller's ACTIVE organization only, granted to authenticated (not anon). The employee SEARCH matches name or employee number (case-insensitive substring).
-- Errors: 28000 (session), 42501 (privilege), 22023 (bad year).
begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112278000') then raise exception 'LADM_DRIFT: ledger row 20261112278000 already exists; this file is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112277000') then raise exception 'LADM_DRIFT: file 65 (ledger 20261112277000) is not applied; apply it first. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_leave_balance_rows(bigint,integer,uuid,uuid,uuid)') is null then raise exception 'LADM_DRIFT: file 64 helper wfo.fn_leave_balance_rows is missing. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_leave_admin_balances(integer,uuid,uuid,text)') is not null or to_regprocedure('wfo.fn_leave_admin_adjustments(integer,uuid,uuid,uuid,integer,integer)') is not null then
    raise exception 'LADM_DRIFT: one of the functions already exists. Nothing was changed.'; end if;
end $preflight$;

create function wfo.fn_leave_admin_balances(p_year integer, p_entity uuid default null, p_type uuid default null, p_search text default null) returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'mfin', 'admin', 'pg_temp' as $f$
declare v_org bigint;
begin
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LEAVE'], 'READ') then raise exception 'Not authorized to view leave balances.' using errcode = '42501'; end if;
  if p_year is null or p_year not between 2000 and 2100 then raise exception 'year must be between 2000 and 2100.' using errcode = '22023'; end if;
  return jsonb_build_object('year', p_year, 'rows', coalesce((
    select jsonb_agg(jsonb_build_object('employee_id', b.employee_id, 'employee_number', e.employee_number, 'name', btrim(e.first_name || ' ' || e.last_name), 'legal_entity_id', e.legal_entity_uuid, 'legal_entity_code', le.legal_entity_code,
             'leave_type_id', b.leave_type_id, 'leave_type_code', t.leave_type_code, 'leave_type_name', t.leave_type_name, 'requires_approval', t.requires_approval, 'has_policy', b.has_policy, 'allow_negative', b.allow_negative,
             'entitled', b.entitled, 'used', b.used, 'pending', b.pending, 'balance', b.balance, 'available', b.available) order by e.last_name, e.first_name, e.employee_number, t.leave_type_name)
      from wfo.fn_leave_balance_rows(v_org, p_year, null, p_entity, p_type) b
      join wfo.wfo_employee e on e.employee_id = b.employee_id and e.organization_id = v_org
      join wfo.wfo_leave_type t on t.leave_type_id = b.leave_type_id
      left join mfin.legal_entity le on le.id = e.legal_entity_uuid
     where nullif(btrim(p_search), '') is null or (e.first_name || ' ' || e.last_name || ' ' || coalesce(e.employee_number, '')) ilike '%' || btrim(p_search) || '%'), '[]'::jsonb));
end
$f$;
revoke all on function wfo.fn_leave_admin_balances(integer, uuid, uuid, text) from public, anon;
grant execute on function wfo.fn_leave_admin_balances(integer, uuid, uuid, text) to authenticated;

create function wfo.fn_leave_admin_adjustments(p_year integer, p_entity uuid default null, p_type uuid default null, p_employee uuid default null, p_limit integer default 50, p_offset integer default 0) returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp' as $f$
declare v_org bigint; v_total bigint; v_rows jsonb; v_lim integer := least(greatest(coalesce(p_limit, 50), 1), 200); v_off integer := greatest(coalesce(p_offset, 0), 0);
begin
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LEAVE'], 'READ') then raise exception 'Not authorized to view leave adjustments.' using errcode = '42501'; end if;
  if p_year is null or p_year not between 2000 and 2100 then raise exception 'year must be between 2000 and 2100.' using errcode = '22023'; end if;
  select count(*) into v_total from wfo.wfo_leave_ledger l join wfo.wfo_employee e on e.employee_id = l.employee_id
   where l.organization_id = v_org and l.leave_year = p_year and (p_type is null or l.leave_type_id = p_type) and (p_employee is null or l.employee_id = p_employee) and (p_entity is null or e.legal_entity_uuid = p_entity);
  select coalesce(jsonb_agg(x.j order by x.created_at desc, x.id desc), '[]'::jsonb) into v_rows from (
    select l.created_at, l.ledger_entry_id as id, jsonb_build_object('ledger_entry_id', l.ledger_entry_id, 'created_at', l.created_at, 'employee_id', l.employee_id, 'name', btrim(e.first_name || ' ' || e.last_name),
           'leave_type_id', l.leave_type_id, 'leave_type_name', t.leave_type_name, 'leave_year', l.leave_year, 'entry_type', l.entry_type, 'amount', l.amount, 'reason', l.reason, 'leave_request_id', l.leave_request_id, 'created_by', l.created_by) as j
      from wfo.wfo_leave_ledger l join wfo.wfo_employee e on e.employee_id = l.employee_id join wfo.wfo_leave_type t on t.leave_type_id = l.leave_type_id
     where l.organization_id = v_org and l.leave_year = p_year and (p_type is null or l.leave_type_id = p_type) and (p_employee is null or l.employee_id = p_employee) and (p_entity is null or e.legal_entity_uuid = p_entity)
     order by l.created_at desc, l.ledger_entry_id desc limit v_lim offset v_off) x;
  return jsonb_build_object('total', v_total, 'rows', v_rows);
end
$f$;
revoke all on function wfo.fn_leave_admin_adjustments(integer, uuid, uuid, uuid, integer, integer) from public, anon;
grant execute on function wfo.fn_leave_admin_adjustments(integer, uuid, uuid, uuid, integer, integer) to authenticated;

do $postcheck$
begin
  if not has_function_privilege('authenticated', 'wfo.fn_leave_admin_balances(integer,uuid,uuid,text)', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_leave_admin_adjustments(integer,uuid,uuid,uuid,integer,integer)', 'execute')
     or has_function_privilege('anon', 'wfo.fn_leave_admin_balances(integer,uuid,uuid,text)', 'execute') or has_function_privilege('anon', 'wfo.fn_leave_admin_adjustments(integer,uuid,uuid,uuid,integer,integer)', 'execute') then
    raise exception 'LADM_POSTCHECK: the functions do not have the intended ACL. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112278000', 'leave_admin_reads');
commit;
