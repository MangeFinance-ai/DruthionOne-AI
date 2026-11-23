-- PROPOSED -- NOT APPLIED. Round 4, item C (file 65): a leave type can say "needs no approval"; one function approves; the Leave Types form can save a type and its country policies in one transaction.
-- Records itself in supabase_migrations.schema_migrations as 20261112277000 (name leave_requires_approval). Apply AFTER files 61, 62 and 64 (it calls fn_timesheet_autofill_leave from 61, stores half days allowed by 62 and reads the balances of 64).
--
-- WHAT IT ADDS
--   wfo.wfo_leave_type.requires_approval boolean NOT NULL DEFAULT true       every existing type keeps needing approval; nothing changes until someone switches a type off.
--   wfo.fn_leave_apply_approval(request, note)  INTERNAL, not callable by users: the balance check, the USAGE ledger row (one), status approved, decided_by = auth.uid(), revision + 1, and the timesheet fill of file 61.
--   wfo.fn_leave_submit_core(...)                INTERNAL: the whole submit path (checks, ENTITLEMENT row, insert pending, half day, auto approval when the type needs none). BOTH overloads of fn_submit_my_leave_request call it, so they cannot drift.
--   wfo.fn_save_leave_type_with_policies(type_id, values, policies[])   one call = one transaction: the type, then one policy per country row, each through the existing fn_save_leave_type / fn_save_leave_policy (privilege WFO_CFG_LEAVE_TYPE, unchanged).
-- WHAT IT REPLACES (md5 guards of pg_get_functiondef read from production on 11 Nov 2026; the old definitions are saved in wfo.c65_backup):
--   fn_save_leave_type(uuid,jsonb)                                      17209838... + requires_approval on insert and update (default true on insert).
--   fn_submit_my_leave_request(uuid,date,date,text,uuid)                a8b528fc... the five-argument form: same checks, plus half day and automatic approval. Returns the same JSON plus auto_approved and timesheet_flags.
--   fn_submit_my_leave_request(uuid,date,date,text,uuid,text)           b095ae5f... the six-argument form. ** THE LIVE TEXT NEVER WORKED **: it checks the interface 'WFO_LEAVE' (no such interface, so it refuses everyone) and calls wfo.fn_calculate_working_days (no such function);
--                                                                       its RETURNING list also puts the status text into the revision variable. It now delegates to the same core. Same signature and return columns.
--   fn_decide_leave_request(uuid,text,integer,text)                     file 61's text (prosrc md5 6ef295f79b644ce776d54dea0a9845e7); the approve branch now calls fn_leave_apply_approval. It still refuses a self-decision and needs the same privileges.
--   fn_my_leave_types()                                                 6c4b8c0e... DROPPED AND CREATED (a returned column is added: requires_approval), same ACL (authenticated); uses file 64's country rule.
--   fn_my_leave_dashboard()                                             3866931f... the live text reads ledger types in lower case ('accrual', 'debit') that do not exist, so used was always 0; it now reads fn_leave_balance_rows. Keys kept (accrued, used, balance, pending_days); added: available,
--                                                                       allow_negative, has_policy, requires_approval, half_day_flag, automatic.
-- AUTOMATIC APPROVAL, EXACTLY: when requires_approval is false the request is inserted pending (the table guard requires that), then approved in the same transaction by fn_leave_apply_approval with decision_note
--   'Approved automatically: this leave type needs no approval'; decided_by = the employee's own auth.uid(); revision 2. The balance check runs again at approval (pending days of OTHER requests are held back; allow_negative is honoured).
--   fn_decide_leave_request is unchanged in who may decide: nobody approves their own request through it.
-- NOT DONE: the approver is not notified (there is no notification table); a type switched from "needs approval" to "no approval" does not approve the requests already pending.
-- Errors: 28000/42501 (session, privilege), 22023, 23514 (balance, notice, half day), 55000 (not pending), P0002.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112277000') then
    raise exception 'NEEDAPP_DRIFT: ledger row 20261112277000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112272000') then
    raise exception 'NEEDAPP_DRIFT: file 61 (ledger 20261112272000) is not applied; apply it first. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112274000') then
    raise exception 'NEEDAPP_DRIFT: file 62 (ledger 20261112274000) is not applied; apply it first. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112276000') then
    raise exception 'NEEDAPP_DRIFT: file 64 (ledger 20261112276000) is not applied; apply it first. Nothing was changed.';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_leave_type' and column_name = 'requires_approval') then
    raise exception 'NEEDAPP_DRIFT: wfo_leave_type.requires_approval already exists. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_leave_apply_approval(uuid,text)') is not null or to_regprocedure('wfo.fn_leave_submit_core(uuid,date,date,text,uuid,text)') is not null
     or to_regprocedure('wfo.fn_save_leave_type_with_policies(uuid,jsonb,jsonb)') is not null or to_regclass('wfo.c65_backup') is not null then
    raise exception 'NEEDAPP_DRIFT: an object this file creates already exists. Nothing was changed.';
  end if;
  if md5(pg_get_functiondef(to_regprocedure('wfo.fn_save_leave_type(uuid,jsonb)'))) is distinct from '17209838ea82dab92f54a642a4043bb1' then
    raise exception 'NEEDAPP_DRIFT: wfo.fn_save_leave_type(uuid,jsonb) is not the body this file was written against (pg_get_functiondef md5 17209838ea82dab92f54a642a4043bb1, read from production 11 Nov 2026). Send the live definition again. Nothing was changed.';
  end if;
  if md5(pg_get_functiondef(to_regprocedure('wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid)'))) is distinct from 'a8b528fcb6f66f987a6e8f2cba683c95' then
    raise exception 'NEEDAPP_DRIFT: wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid) is not the body this file was written against (pg_get_functiondef md5 a8b528fcb6f66f987a6e8f2cba683c95, read from production 11 Nov 2026). Send the live definition again. Nothing was changed.';
  end if;
  if md5(pg_get_functiondef(to_regprocedure('wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid,text)'))) is distinct from 'b095ae5ffc61dc998f8bb87248f1769e' then
    raise exception 'NEEDAPP_DRIFT: wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid,text) is not the body this file was written against (pg_get_functiondef md5 b095ae5ffc61dc998f8bb87248f1769e, read from production 11 Nov 2026). Send the live definition again. Nothing was changed.';
  end if;
  if md5(pg_get_functiondef(to_regprocedure('wfo.fn_my_leave_types()'))) is distinct from '6c4b8c0e1eb7988c2f4d986005d22163' then
    raise exception 'NEEDAPP_DRIFT: wfo.fn_my_leave_types() is not the body this file was written against (pg_get_functiondef md5 6c4b8c0e1eb7988c2f4d986005d22163, read from production 11 Nov 2026). Send the live definition again. Nothing was changed.';
  end if;
  if md5(pg_get_functiondef(to_regprocedure('wfo.fn_my_leave_dashboard()'))) is distinct from '3866931f5e2c2fa52a59e04163c8dc06' then
    raise exception 'NEEDAPP_DRIFT: wfo.fn_my_leave_dashboard() is not the body this file was written against (pg_get_functiondef md5 3866931f5e2c2fa52a59e04163c8dc06, read from production 11 Nov 2026). Send the live definition again. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_decide_leave_request(uuid,text,integer,text)')) is distinct from '6ef295f79b644ce776d54dea0a9845e7' then
    raise exception 'NEEDAPP_DRIFT: wfo.fn_decide_leave_request is not the body file 61 installs (prosrc md5 6ef295f79b644ce776d54dea0a9845e7). Nothing was changed.';
  end if;
  if exists (select 1 from pg_depend d join pg_rewrite r on r.oid = d.objid join pg_class c on c.oid = r.ev_class where d.refobjid = to_regprocedure('wfo.fn_my_leave_types()')) then
    raise exception 'NEEDAPP_DRIFT: a view depends on fn_my_leave_types(); it is dropped and recreated. Nothing was changed.';
  end if;
end $preflight$;

create table wfo.c65_backup (name text primary key, def text not null);
revoke all on table wfo.c65_backup from public, anon, authenticated;
insert into wfo.c65_backup select s, pg_get_functiondef(to_regprocedure(s)) from unnest(array['wfo.fn_save_leave_type(uuid,jsonb)', 'wfo.fn_decide_leave_request(uuid,text,integer,text)', 'wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid)',
  'wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid,text)', 'wfo.fn_my_leave_types()', 'wfo.fn_my_leave_dashboard()']) s;

alter table wfo.wfo_leave_type add column requires_approval boolean not null default true;
comment on column wfo.wfo_leave_type.requires_approval is 'true (default): a request waits for a manager or HR. false: a request is approved the moment it is submitted (balance still checked; the USAGE row and the timesheet fill are the same as an approval).';

-- Internal functions first (the replaced ones call them) -----------------------------------------------------------------------------------------------
create function wfo.fn_leave_apply_approval(p_leave_request_id uuid, p_note text) returns jsonb
language plpgsql security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp' as $f$
declare
  v_req     wfo.wfo_leave_request;
  v_balance numeric;
  v_entitled boolean;
  v_pending numeric;
  v_pol     record;
begin
  select * into v_req from wfo.wfo_leave_request where leave_request_id = p_leave_request_id for update;
  if not found then raise exception 'Leave request not found.' using errcode = 'P0002'; end if;
  if v_req.status <> 'pending' then
    raise exception 'Only pending leave requests can be approved (this one is %).', v_req.status using errcode = '55000';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('wfo.leave:' || v_req.employee_id::text, 0));
  select p.allow_negative, p.annual_entitlement into v_pol from wfo.wfo_leave_policy p where p.leave_policy_id = v_req.leave_policy_id;
  select coalesce(sum(l.amount), 0), coalesce(bool_or(l.entry_type = 'ENTITLEMENT'), false) into v_balance, v_entitled
    from wfo.wfo_leave_ledger l
   where l.organization_id = v_req.organization_id and l.employee_id = v_req.employee_id and l.leave_type_id = v_req.leave_type_id and l.leave_year = v_req.leave_year;
  if not v_entitled then v_balance := v_balance + v_pol.annual_entitlement; end if;
  select coalesce(sum(q.days), 0) into v_pending
    from wfo.wfo_leave_request q
   where q.organization_id = v_req.organization_id and q.employee_id = v_req.employee_id and q.leave_type_id = v_req.leave_type_id
     and q.leave_year = v_req.leave_year and q.status = 'pending' and q.leave_request_id <> v_req.leave_request_id;
  if not v_pol.allow_negative and v_balance - v_pending < v_req.days then
    raise exception 'Insufficient leave balance to approve: % day(s) available, % requested.', v_balance - v_pending, v_req.days using errcode = '23514';
  end if;
  insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount, leave_request_id, leave_policy_id)
  values (v_req.organization_id, v_req.employee_id, v_req.leave_type_id, v_req.leave_year, 'USAGE', -v_req.days, v_req.leave_request_id, v_req.leave_policy_id);
  update wfo.wfo_leave_request
     set status = 'approved', decided_at = now(), decided_by = auth.uid(), decision_note = nullif(btrim(p_note), ''), revision_number = revision_number + 1
   where leave_request_id = v_req.leave_request_id;
  -- File 61: the approved days are written into the employee's draft timesheets (a submitted or approved week is left alone and flagged). Same call for a manager's approval and an automatic one.
  return wfo.fn_timesheet_autofill_leave(v_req.leave_request_id);
end
$f$;
revoke all on function wfo.fn_leave_apply_approval(uuid, text) from public, anon, authenticated;

create function wfo.fn_leave_submit_core(p_leave_type_id uuid, p_start_date date, p_end_date date, p_reason text, p_client_request_id uuid, p_half_day_flag text)
 returns jsonb
 language plpgsql security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp'
as $f$
declare
  v_org      bigint;
  v_emp      uuid;
  v_existing wfo.wfo_leave_request;
  r          record;
  v_id       uuid;
  v_days     numeric;
  v_auto     boolean;
  v_flags    jsonb := '[]'::jsonb;
  v_status   text := 'pending';
  v_rev      integer := 1;
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_LEAVE'], 'CREATE') then
    raise exception 'Not authorized to request leave.' using errcode = '42501';
  end if;
  v_emp := wfo.fn_current_employee_id();
  if v_emp is null then raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002'; end if;
  if p_client_request_id is null then raise exception 'client_request_id is required.' using errcode = '22023'; end if;
  if p_reason is not null and char_length(p_reason) > 2000 then raise exception 'The reason is too long (2000 characters at most).' using errcode = '23514'; end if;

  -- Serialize this employee's leave writes: overlap and balance checks below cannot race.
  perform pg_advisory_xact_lock(hashtextextended('wfo.leave:' || v_emp::text, 0));

  -- Idempotent replay: the same client_request_id returns the original request.
  select * into v_existing from wfo.wfo_leave_request where organization_id = v_org and client_request_id = p_client_request_id;
  if found then
    if v_existing.employee_id <> v_emp then
      raise exception 'This client_request_id is already used by another request.' using errcode = '23505';
    end if;
    return jsonb_build_object('leave_request_id', v_existing.leave_request_id, 'status', v_existing.status, 'days', v_existing.days,
                              'leave_year', v_existing.leave_year, 'revision_number', v_existing.revision_number, 'replayed', true,
                              'auto_approved', v_existing.status = 'approved' and v_existing.decision_note like 'Approved automatically%', 'timesheet_flags', '[]'::jsonb);
  end if;

  select * into r from wfo.fn_leave_resolve_request(v_org, v_emp, p_leave_type_id, p_start_date, p_end_date, null, true);

  -- File 65: a half day (first_half or second_half) is a single working day that takes 0.5 day from the balance (the whole-days check was relaxed for exactly this by file 62).
  if p_half_day_flag is not null then
    if p_half_day_flag not in ('first_half', 'second_half') then
      raise exception 'half_day_flag must be first_half or second_half.' using errcode = '23514';
    end if;
    if p_start_date <> p_end_date then
      raise exception 'Half-day leave must be on a single day.' using errcode = '23514';
    end if;
  end if;
  v_days := case when p_half_day_flag is not null then 0.5 else r.o_working_days end;

  if exists (select 1 from wfo.wfo_leave_request q where q.organization_id = v_org and q.employee_id = v_emp
             and q.status in ('pending', 'approved') and q.start_date <= p_end_date and q.end_date >= p_start_date) then
    raise exception 'You already have pending or approved leave overlapping % to %.', p_start_date, p_end_date using errcode = '23514';
  end if;
  if not r.o_allow_negative and r.o_available < v_days then
    raise exception 'Insufficient leave balance: % day(s) available, % requested.', r.o_available, v_days using errcode = '23514';
  end if;

  -- Up-front annual entitlement, written once per employee, type and leave year (unique index).
  insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount, leave_policy_id, reason)
  select v_org, v_emp, p_leave_type_id, r.o_leave_year, 'ENTITLEMENT', p.annual_entitlement, p.leave_policy_id, 'Annual entitlement from leave policy'
  from wfo.wfo_leave_policy p
  where p.leave_policy_id = r.o_leave_policy_id and p.annual_entitlement > 0
  on conflict do nothing;

  insert into wfo.wfo_leave_request (organization_id, employee_id, leave_type, leave_type_id, leave_policy_id, holiday_calendar_id,
                                     leave_year, start_date, end_date, days, reason, status, client_request_id, half_day_flag)
  values (v_org, v_emp, r.o_leave_type_code, p_leave_type_id, r.o_leave_policy_id, r.o_holiday_calendar_id,
          r.o_leave_year, p_start_date, p_end_date, v_days, nullif(btrim(p_reason), ''), 'pending', p_client_request_id, p_half_day_flag)
  returning leave_request_id into v_id;

  -- File 65: a leave type that needs no approval is approved in the SAME transaction, by the same shared function a manager's approval uses (same balance check, one USAGE row, the timesheet fill).
  select not t.requires_approval into v_auto from wfo.wfo_leave_type t where t.leave_type_id = p_leave_type_id;
  if v_auto then
    v_flags := wfo.fn_leave_apply_approval(v_id, 'Approved automatically: this leave type needs no approval');
    select q.status, q.revision_number into v_status, v_rev from wfo.wfo_leave_request q where q.leave_request_id = v_id;
  end if;

  return jsonb_build_object('leave_request_id', v_id, 'status', v_status, 'days', v_days, 'leave_year', r.o_leave_year,
                            'revision_number', v_rev, 'replayed', false, 'auto_approved', coalesce(v_auto, false), 'timesheet_flags', v_flags);
end $f$;
revoke all on function wfo.fn_leave_submit_core(uuid, date, date, text, uuid, text) from public, anon, authenticated;

-- Replaced functions (md5 guarded above) ------------------------------------------------------------------------------------------------------------------
create or replace function wfo.fn_save_leave_type(p_leave_type_id uuid, p_values jsonb)
 returns uuid
 language plpgsql security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp'
as $f$
declare
  v_org bigint;
  v_row wfo.wfo_leave_type;
  v_id  uuid;
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if p_values is null or jsonb_typeof(p_values) <> 'object' then
    raise exception 'Leave type values must be a JSON object.' using errcode = '22023';
  end if;

  if p_leave_type_id is null then
    if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_CFG_LEAVE_TYPE'], 'CREATE') then
      raise exception 'Not authorized to create leave types.' using errcode = '42501';
    end if;
    insert into wfo.wfo_leave_type (organization_id, leave_type_code, leave_type_name, description, is_paid, is_active,
                                    requires_attachment, min_notice_days, max_consecutive_days, requires_approval)
    values (v_org, btrim(p_values ->> 'leave_type_code'), btrim(p_values ->> 'leave_type_name'), nullif(btrim(p_values ->> 'description'), ''),
            coalesce((p_values ->> 'is_paid')::boolean, true), coalesce((p_values ->> 'is_active')::boolean, true),
            coalesce((p_values ->> 'requires_attachment')::boolean, false), coalesce((p_values ->> 'min_notice_days')::integer, 0),
            (p_values ->> 'max_consecutive_days')::integer, coalesce((p_values ->> 'requires_approval')::boolean, true))
    returning leave_type_id into v_id;
    return v_id;
  end if;

  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_CFG_LEAVE_TYPE'], 'UPDATE') then
    raise exception 'Not authorized to update leave types.' using errcode = '42501';
  end if;
  select * into v_row from wfo.wfo_leave_type where leave_type_id = p_leave_type_id and organization_id = v_org for update;
  if not found then raise exception 'Leave type not found.' using errcode = 'P0002'; end if;
  if p_values ? 'leave_type_code' and btrim(p_values ->> 'leave_type_code') is distinct from v_row.leave_type_code then
    raise exception 'A leave type code cannot be changed after creation.' using errcode = '23514';
  end if;
  update wfo.wfo_leave_type set
    leave_type_name      = case when p_values ? 'leave_type_name' then btrim(p_values ->> 'leave_type_name') else leave_type_name end,
    description          = case when p_values ? 'description' then nullif(btrim(p_values ->> 'description'), '') else description end,
    is_paid              = case when p_values ? 'is_paid' then (p_values ->> 'is_paid')::boolean else is_paid end,
    is_active            = case when p_values ? 'is_active' then (p_values ->> 'is_active')::boolean else is_active end,
    requires_attachment  = case when p_values ? 'requires_attachment' then (p_values ->> 'requires_attachment')::boolean else requires_attachment end,
    requires_approval    = case when p_values ? 'requires_approval' then (p_values ->> 'requires_approval')::boolean else requires_approval end,
    min_notice_days      = case when p_values ? 'min_notice_days' then (p_values ->> 'min_notice_days')::integer else min_notice_days end,
    max_consecutive_days = case when p_values ? 'max_consecutive_days' then (p_values ->> 'max_consecutive_days')::integer else max_consecutive_days end
  where leave_type_id = v_row.leave_type_id;
  return v_row.leave_type_id;
exception
  when unique_violation then
    raise exception 'A leave type with this code already exists in the organization.' using errcode = '23505';
end $f$;

create or replace function wfo.fn_decide_leave_request(p_leave_request_id uuid, p_decision text, p_expected_revision integer, p_reason text default null) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org      bigint;
  v_caller   uuid;
  v_req      wfo.wfo_leave_request;
  v_emp      record;
  v_hr       boolean;
  v_mgr      boolean;
  v_flags    jsonb := '[]'::jsonb;
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if p_decision is null or p_decision not in ('approved', 'rejected') then
    raise exception 'Decision must be approved or rejected.' using errcode = '22023';
  end if;

  select * into v_req from wfo.wfo_leave_request where organization_id = v_org and leave_request_id = p_leave_request_id for update;
  if not found then raise exception 'Leave request not found.' using errcode = 'P0002'; end if;

  v_caller := wfo.fn_current_employee_id();
  select e.manager_employee_id, e.auth_user_id into v_emp from wfo.wfo_employee e
   where e.organization_id = v_org and e.employee_id = v_req.employee_id;
  if v_req.employee_id = v_caller or v_emp.auth_user_id = auth.uid() then
    raise exception 'You cannot decide your own leave request.' using errcode = '42501';
  end if;
  v_hr  := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LEAVE'], 'APPROVE');
  v_mgr := v_caller is not null and v_emp.manager_employee_id = v_caller
           and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_TEAM_LEAVE'], 'APPROVE');
  if not (v_hr or v_mgr) then
    raise exception 'Not authorized to decide this leave request.' using errcode = '42501';
  end if;
  if v_req.status <> 'pending' then
    raise exception 'Only pending leave requests can be decided (this one is %).', v_req.status using errcode = '55000';
  end if;
  if p_expected_revision is distinct from v_req.revision_number then
    raise exception 'This leave request has changed (now revision %); reload and try again.', v_req.revision_number using errcode = '40001';
  end if;

  if p_decision = 'rejected' then
    if btrim(coalesce(p_reason, '')) = '' then raise exception 'A rejection needs a reason.' using errcode = '23514'; end if;
    update wfo.wfo_leave_request
       set status = 'rejected', decided_at = now(), decided_by = auth.uid(), decision_note = btrim(p_reason),
           revision_number = revision_number + 1
     where leave_request_id = v_req.leave_request_id;
  else
    -- File 65: the approval side effects (balance check, USAGE row, status, timesheet fill) live in ONE function that fn_submit_my_leave_request also calls for a type that needs no approval, so the two paths cannot drift.
    v_flags := wfo.fn_leave_apply_approval(v_req.leave_request_id, p_reason);
  end if;
  return jsonb_build_object('leave_request_id', v_req.leave_request_id, 'status', p_decision, 'revision_number', v_req.revision_number + 1, 'timesheet_flags', v_flags);
end 
$f$;

create or replace function wfo.fn_submit_my_leave_request(p_leave_type_id uuid, p_start_date date, p_end_date date, p_reason text, p_client_request_id uuid)
 returns jsonb
 language plpgsql security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp'
as $f$
begin
  return wfo.fn_leave_submit_core(p_leave_type_id, p_start_date, p_end_date, p_reason, p_client_request_id, null);
end
$f$;

-- The live six-argument form has DEFAULTS on its last three parameters, so a five-argument call matched BOTH overloads ("function is not unique"). It is recreated without defaults: each call shape now names exactly one function.
drop function wfo.fn_submit_my_leave_request(uuid, date, date, text, uuid, text);
create function wfo.fn_submit_my_leave_request(p_leave_type_id uuid, p_start_date date, p_end_date date, p_reason text, p_client_request_id uuid, p_half_day_flag text)
 returns table(leave_request_id uuid, status text, days numeric, revision_number integer)
 language plpgsql security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp'
as $f$
declare v jsonb;
begin
  -- The 11 Nov production text of this overload checks the interface 'WFO_LEAVE' (no such interface: it refuses everyone) and calls wfo.fn_calculate_working_days (no such function). It never worked. It now takes the same path as the five-argument form.
  v := wfo.fn_leave_submit_core(p_leave_type_id, p_start_date, p_end_date, p_reason, coalesce(p_client_request_id, gen_random_uuid()), p_half_day_flag);
  return query select (v ->> 'leave_request_id')::uuid, v ->> 'status', (v ->> 'days')::numeric, (v ->> 'revision_number')::integer;
end
$f$;
revoke all on function wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid,text) from public, anon;
grant execute on function wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid,text) to authenticated;

create or replace function wfo.fn_my_leave_dashboard() returns jsonb
 language plpgsql security definer set search_path to 'wfo', 'admin', 'pg_temp'
as $f$
declare
  v_org  bigint := admin.fn_caller_organization_id();
  v_emp  uuid   := wfo.fn_current_employee_id();
  v_year integer := extract(year from current_date)::integer;
begin
  if v_org is null or v_emp is null then
    raise exception 'Active organization or employee not found.' using errcode = '42501';
  end if;
  -- File 65: the balances come from wfo.fn_leave_balance_rows (file 64), the same arithmetic the resolver and Leave Administration use. The 11 Nov production text read ledger entry types in lower case
  -- ('accrual', 'opening', 'debit') that do not exist (the ledger holds ENTITLEMENT, OPENING, USAGE and so on), so 'used' was always 0 and 'accrued' ignored every real entry. Keys keep their names; new keys are added.
  return jsonb_build_object(
    'balances', coalesce((
      select jsonb_agg(jsonb_build_object(
               'leave_type_id', b.leave_type_id, 'leave_type_code', t.leave_type_code, 'leave_type_name', t.leave_type_name, 'is_paid', t.is_paid,
               'requires_approval', t.requires_approval, 'leave_year', v_year, 'accrued', b.entitled, 'used', b.used, 'balance', b.balance,
               'pending_days', b.pending, 'available', b.available, 'allow_negative', b.allow_negative, 'has_policy', b.has_policy) order by t.leave_type_name)
        from wfo.fn_leave_balance_rows(v_org, v_year, v_emp) b join wfo.wfo_leave_type t on t.leave_type_id = b.leave_type_id), '[]'::jsonb),
    'history', coalesce((
      select jsonb_agg(jsonb_build_object(
               'leave_request_id', lr.leave_request_id, 'leave_type', lr.leave_type, 'leave_type_id', lr.leave_type_id, 'start_date', lr.start_date, 'end_date', lr.end_date,
               'days', lr.days, 'half_day_flag', lr.half_day_flag, 'reason', lr.reason, 'status', lr.status, 'submitted_at', lr.submitted_at, 'decided_at', lr.decided_at,
               'decision_note', lr.decision_note, 'automatic', (lr.status = 'approved' and lr.decision_note like 'Approved automatically%'), 'cancellable', lr.status = 'pending'
             ) order by lr.submitted_at desc)
        from (select * from wfo.wfo_leave_request where employee_id = v_emp and organization_id = v_org order by submitted_at desc limit 50) lr), '[]'::jsonb));
end
$f$;

drop function wfo.fn_my_leave_types();
create function wfo.fn_my_leave_types()
 returns table(leave_type_id uuid, leave_type_code text, leave_type_name text, description text, is_paid boolean, requires_attachment boolean, min_notice_days integer, max_consecutive_days integer, requires_approval boolean)
 language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp'
as $f$
#variable_conflict use_column
declare
  v_org bigint; v_emp uuid; v_row record; v_country bigint; v_from date;
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_LEAVE'], 'READ') then
    raise exception 'Not authorized to view your leave.' using errcode = '42501';
  end if;
  v_emp := wfo.fn_current_employee_id();
  if v_emp is null then raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002'; end if;
  select e.employment_type, e.employment_status, e.hire_date into v_row from wfo.wfo_employee e where e.organization_id = v_org and e.employee_id = v_emp;
  if not found then raise exception 'Employee not found in the active organization.' using errcode = 'P0002'; end if;
  if v_row.employment_status not in ('active', 'on_leave', 'on_notice') then
    raise exception 'The employee is not eligible for leave (employment status %).', v_row.employment_status using errcode = '23514';
  end if;
  -- File 65 (with file 64): the same country the resolver uses: work location, else legal entity, else the organization's.
  v_country := wfo.fn_leave_employee_country(v_org, v_emp);
  v_from := greatest(current_date, coalesce(v_row.hire_date, current_date));
  return query
  select t.leave_type_id, t.leave_type_code, t.leave_type_name, t.description, t.is_paid, t.requires_attachment, t.min_notice_days, t.max_consecutive_days, t.requires_approval
    from wfo.wfo_leave_type t
   where t.organization_id = v_org and t.is_active
     and exists (select 1 from wfo.wfo_leave_policy p
                  where p.organization_id = v_org and p.leave_type_id = t.leave_type_id
                    and (p.country_id is null or p.country_id = v_country) and (p.employment_type is null or p.employment_type = v_row.employment_type)
                    and p.effective_from <= v_from and (p.effective_to is null or p.effective_to >= v_from))
   order by t.leave_type_name, t.leave_type_code;
end
$f$;
revoke all on function wfo.fn_my_leave_types() from public, anon;
grant execute on function wfo.fn_my_leave_types() to authenticated;

-- New user-callable function ------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_save_leave_type_with_policies(p_leave_type_id uuid, p_values jsonb, p_policies jsonb default '[]'::jsonb) returns jsonb
language plpgsql security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp' as $f$
declare v_id uuid; v_pol jsonb; v_ids jsonb := '[]'::jsonb; v_pid uuid;
begin
  if p_policies is null then p_policies := '[]'::jsonb; end if;
  if jsonb_typeof(p_policies) <> 'array' then raise exception 'Policies must be a JSON array.' using errcode = '22023'; end if;
  -- One function call is one transaction: if any policy is refused, the leave type is not saved either. Each save keeps its own privilege check (WFO_CFG_LEAVE_TYPE CREATE or UPDATE).
  v_id := wfo.fn_save_leave_type(p_leave_type_id, p_values);
  for v_pol in select * from jsonb_array_elements(p_policies) loop
    v_pid := wfo.fn_save_leave_policy(nullif(v_pol ->> 'leave_policy_id', '')::uuid, (v_pol - 'leave_policy_id') || jsonb_build_object('leave_type_id', v_id));
    v_ids := v_ids || to_jsonb(v_pid);
  end loop;
  return jsonb_build_object('leave_type_id', v_id, 'policy_ids', v_ids);
end
$f$;
revoke all on function wfo.fn_save_leave_type_with_policies(uuid, jsonb, jsonb) from public, anon;
grant execute on function wfo.fn_save_leave_type_with_policies(uuid, jsonb, jsonb) to authenticated;

do $postcheck$
begin
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_save_leave_type(uuid,jsonb)')) is distinct from '8d909c8c3799836683c1285f7de65cc7' then
    raise exception 'NEEDAPP_POSTCHECK: wfo.fn_save_leave_type(uuid,jsonb) is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_decide_leave_request(uuid,text,integer,text)')) is distinct from 'c58dd3628dc1d56e9a488653cc5939e7' then
    raise exception 'NEEDAPP_POSTCHECK: wfo.fn_decide_leave_request(uuid,text,integer,text) is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid)')) is distinct from 'dba173fadc93ef484c253ed218fb5f85' then
    raise exception 'NEEDAPP_POSTCHECK: wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid) is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid,text)')) is distinct from 'd3ea255b83071061c178bf98faa8e668' then
    raise exception 'NEEDAPP_POSTCHECK: wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid,text) is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_my_leave_types()')) is distinct from 'a74de28213e60ca1b0734c888a9e5ba3' then
    raise exception 'NEEDAPP_POSTCHECK: wfo.fn_my_leave_types() is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_my_leave_dashboard()')) is distinct from '0108c7210d7c40b91fb7871a36beb507' then
    raise exception 'NEEDAPP_POSTCHECK: wfo.fn_my_leave_dashboard() is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_leave_submit_core(uuid,date,date,text,uuid,text)')) is distinct from '40b22b6b73fea0b4b84162e5e934d960' then
    raise exception 'NEEDAPP_POSTCHECK: wfo.fn_leave_submit_core(uuid,date,date,text,uuid,text) is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_leave_apply_approval(uuid,text)')) is distinct from '1a573f9a662c506c0699e8544a06a052' then
    raise exception 'NEEDAPP_POSTCHECK: wfo.fn_leave_apply_approval(uuid,text) is not the text this file installs. Rolling back.';
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_leave_apply_approval(uuid,text)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_leave_submit_core(uuid,date,date,text,uuid,text)', 'execute') then
    raise exception 'NEEDAPP_POSTCHECK: an internal function is callable by users. Rolling back.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_save_leave_type_with_policies(uuid,jsonb,jsonb)', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_my_leave_types()', 'execute')
     or has_function_privilege('anon', 'wfo.fn_my_leave_types()', 'execute') or has_function_privilege('anon', 'wfo.fn_save_leave_type_with_policies(uuid,jsonb,jsonb)', 'execute') then
    raise exception 'NEEDAPP_POSTCHECK: the user-callable functions do not have the intended ACL. Rolling back.';
  end if;
  if (select count(*) from wfo.wfo_leave_type where not requires_approval) <> 0 then
    raise exception 'NEEDAPP_POSTCHECK: an existing leave type does not need approval; every existing type must keep needing it. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112277000', 'leave_requires_approval');

commit;
