-- ⚠️ PROPOSED -- NOT APPLIED. supabase/ats-adoption/20261111092000_bulk_selected_decisions_PROPOSED.sql
--
-- WHY: the owner, 10 Nov 2026: row checkboxes and "Actions on selected rows" on Team approvals (timesheets and leave) and on
-- the customer and vendor invoice lists, like Pay runs. Acting on the ticked rows must be ONE database call per kind, so either
-- every ticked record changes or none does.
--
-- WHAT IT ADDS (three wrappers; no table, column, role, grant-to-role or existing-function change):
--   wfo.fn_review_timesheets(p_timesheet_ids uuid[], p_decision text, p_reason text)          returns jsonb {decided}
--   wfo.fn_decide_leave_requests(p_leave_request_ids uuid[], p_decision text, p_reason text)  returns jsonb {decided}
--   mfin.fn_mfin_void_invoices(p_payload jsonb {direction 'in'|'out', invoiceIds [uuid], reason, voidDate?}) returns jsonb {voided}
--
-- HOW: each wrapper checks the session (active account, no forced password change, an active organization) and the id list
-- (1 to 200, distinct, no null), then calls the EXISTING single-record function once per id, in id order:
--   wfo.fn_review_timesheet(uuid, text, text)                    live md5 b46c90e6… (10 Nov 2026)
--   wfo.fn_decide_leave_request(uuid, text, integer, text)       live md5 925816b0…; the expected revision is the row's current
--                                                                 revision, read just before the call, exactly as the app's
--                                                                 single-record path does today (reviewTeamLeaveRequest)
--   mfin.fn_mfin_void_ar_invoice(jsonb) / fn_mfin_void_ap_invoice(jsonb)  with the same payload keys the app sends
-- So every rule of the single path (organization, interface privilege, who may decide, status, period close, posting) is the
-- single path's own, unchanged. If ANY record is refused, the wrapper raises with that record's position and the original
-- message and SQLSTATE, and the whole call rolls back: nothing was changed.
-- The timesheet wrapper adds the forced-password-change check that the live fn_review_timesheet lacks (C1 audit, 10 Nov 2026).
--
-- SAFETY: one transaction; the preflight raises BULK_DECISIONS_DRIFT if a called function is missing, a wrapper already exists,
-- or the ledger row is present. Postcheck: SECURITY DEFINER, fixed search_path, EXECUTE to authenticated only.
-- Records ledger version 20261111092000 (name bulk_selected_decisions). Apply BEFORE deploying the app build that calls them
-- (the single-record buttons keep working either way).
-- Rollback: rollbacks/20261111092000_bulk_selected_decisions_PROPOSED_rollback.sql
-- Verify:   20261111092000_bulk_selected_decisions_VERIFY.sql (read-only). Local test: tests/bulk_selected_decisions_pglite.mjs

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261111092000') then
    raise exception 'BULK_DECISIONS_DRIFT: ledger row 20261111092000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_review_timesheets(uuid[], text, text)') is not null
     or to_regprocedure('wfo.fn_decide_leave_requests(uuid[], text, text)') is not null
     or to_regprocedure('mfin.fn_mfin_void_invoices(jsonb)') is not null then
    raise exception 'BULK_DECISIONS_DRIFT: a bulk wrapper already exists. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_review_timesheet(uuid, text, text)') is null
     or to_regprocedure('wfo.fn_decide_leave_request(uuid, text, integer, text)') is null
     or to_regprocedure('mfin.fn_mfin_void_ar_invoice(jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_void_ap_invoice(jsonb)') is null
     or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_caller_organization_id()') is null then
    raise exception 'BULK_DECISIONS_DRIFT: a function this file calls is missing. Nothing was changed.';
  end if;
end
$preflight$;

-- Internal: the session and id-list checks shared by the three wrappers. Not executable by any client role.
create function admin.fn_bulk_selection_check(p_ids uuid[], p_max integer)
returns integer
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_n integer := coalesce(cardinality(p_ids), 0);
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if admin.fn_caller_organization_id() is null then
    raise exception 'There is no active organization for this session.' using errcode = '42501';
  end if;
  if v_n = 0 then
    raise exception 'Select at least one record.' using errcode = '23514';
  end if;
  if v_n > p_max then
    raise exception 'Select at most % records at a time.', p_max using errcode = '23514';
  end if;
  if array_position(p_ids, null) is not null then
    raise exception 'The selection contains an empty id.' using errcode = '23514';
  end if;
  if (select count(distinct x) from unnest(p_ids) x) <> v_n then
    raise exception 'The selection lists a record more than once.' using errcode = '23514';
  end if;
  return v_n;
end;
$function$;
revoke all on function admin.fn_bulk_selection_check(uuid[], integer) from public, anon, authenticated;

create function wfo.fn_review_timesheets(p_timesheet_ids uuid[], p_decision text, p_reason text default null)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_n integer;
  v_i integer := 0;
  v_id uuid;
  v_state text;
  v_msg text;
begin
  v_n := admin.fn_bulk_selection_check(p_timesheet_ids, 200);
  for v_id in select x from unnest(p_timesheet_ids) x order by x loop
    v_i := v_i + 1;
    begin
      perform wfo.fn_review_timesheet(v_id, p_decision, p_reason);
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
      raise exception using errcode = v_state,
        message = format('Timesheet %s of %s was refused, so none of the selected timesheets was changed: %s', v_i, v_n, v_msg);
    end;
  end loop;
  return jsonb_build_object('decided', v_n, 'decision', p_decision);
end;
$function$;
revoke all on function wfo.fn_review_timesheets(uuid[], text, text) from public, anon;
grant execute on function wfo.fn_review_timesheets(uuid[], text, text) to authenticated;

create function wfo.fn_decide_leave_requests(p_leave_request_ids uuid[], p_decision text, p_reason text default null)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_n integer;
  v_i integer := 0;
  v_id uuid;
  v_rev integer;
  v_state text;
  v_msg text;
begin
  v_n := admin.fn_bulk_selection_check(p_leave_request_ids, 200);
  for v_id in select x from unnest(p_leave_request_ids) x order by x loop
    v_i := v_i + 1;
    begin
      select revision_number into v_rev from wfo.wfo_leave_request where leave_request_id = v_id;
      if not found then
        raise exception 'Leave request % does not exist.', v_id using errcode = 'P0002';
      end if;
      perform wfo.fn_decide_leave_request(v_id, p_decision, v_rev, p_reason);
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
      raise exception using errcode = v_state,
        message = format('Leave request %s of %s was refused, so none of the selected requests was changed: %s', v_i, v_n, v_msg);
    end;
  end loop;
  return jsonb_build_object('decided', v_n, 'decision', p_decision);
end;
$function$;
revoke all on function wfo.fn_decide_leave_requests(uuid[], text, text) from public, anon;
grant execute on function wfo.fn_decide_leave_requests(uuid[], text, text) to authenticated;

create function mfin.fn_mfin_void_invoices(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare
  v_direction text := p_payload->>'direction';
  v_reason text := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  v_void_date text := nullif(btrim(coalesce(p_payload->>'voidDate', '')), '');
  v_ids uuid[];
  v_n integer;
  v_i integer := 0;
  v_id uuid;
  v_item jsonb;
  v_state text;
  v_msg text;
begin
  if p_payload is null or jsonb_typeof(p_payload) <> 'object'
     or exists (select 1 from jsonb_object_keys(p_payload) k where k not in ('direction', 'invoiceIds', 'reason', 'voidDate')) then
    raise exception 'The request has an unknown or missing field.' using errcode = '23514';
  end if;
  if v_direction is null or v_direction not in ('in', 'out') then
    raise exception 'direction must be in (customer invoices) or out (vendor bills).' using errcode = '23514';
  end if;
  if v_reason is null then
    raise exception 'A reason is required to void.' using errcode = '23514';
  end if;
  if jsonb_typeof(p_payload->'invoiceIds') is distinct from 'array' then
    raise exception 'invoiceIds must be a list.' using errcode = '23514';
  end if;
  begin
    select array_agg(x::uuid) into v_ids from jsonb_array_elements_text(p_payload->'invoiceIds') x;
  exception when invalid_text_representation then
    raise exception 'invoiceIds contains a value that is not an id.' using errcode = '23514';
  end;
  v_n := admin.fn_bulk_selection_check(v_ids, 200);
  for v_id in select x from unnest(v_ids) x order by x loop
    v_i := v_i + 1;
    v_item := jsonb_build_object(case when v_direction = 'in' then 'arInvoiceId' else 'apInvoiceId' end, v_id::text, 'reason', v_reason);
    if v_void_date is not null then v_item := v_item || jsonb_build_object('voidDate', v_void_date); end if;
    begin
      if v_direction = 'in' then perform mfin.fn_mfin_void_ar_invoice(v_item);
      else perform mfin.fn_mfin_void_ap_invoice(v_item);
      end if;
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
      raise exception using errcode = v_state,
        message = format('Invoice %s of %s was refused, so none of the selected invoices was voided: %s', v_i, v_n, v_msg);
    end;
  end loop;
  return jsonb_build_object('voided', v_n, 'direction', v_direction);
end;
$function$;
revoke all on function mfin.fn_mfin_void_invoices(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_void_invoices(jsonb) to authenticated;

insert into supabase_migrations.schema_migrations (version, name) values ('20261111092000', 'bulk_selected_decisions');

do $postcheck$
declare
  v_fn text;
begin
  foreach v_fn in array array['wfo.fn_review_timesheets(uuid[], text, text)', 'wfo.fn_decide_leave_requests(uuid[], text, text)',
                              'mfin.fn_mfin_void_invoices(jsonb)'] loop
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_fn))
       or (select proconfig is null from pg_proc where oid = to_regprocedure(v_fn))
       or has_function_privilege('anon', v_fn, 'execute')
       or not has_function_privilege('authenticated', v_fn, 'execute')
       or exists (select 1 from pg_proc p, aclexplode(p.proacl) e where p.oid = to_regprocedure(v_fn) and e.grantee = 0) then
      raise exception 'BULK_DECISIONS_DRIFT: postcheck failed for %: definer, search_path or grants are wrong. Rolling back.', v_fn;
    end if;
  end loop;
  if has_function_privilege('authenticated', 'admin.fn_bulk_selection_check(uuid[], integer)', 'execute')
     or has_function_privilege('anon', 'admin.fn_bulk_selection_check(uuid[], integer)', 'execute') then
    raise exception 'BULK_DECISIONS_DRIFT: postcheck failed: the internal check helper is client-callable. Rolling back.';
  end if;
end
$postcheck$;

notify pgrst, 'reload schema';

commit;
