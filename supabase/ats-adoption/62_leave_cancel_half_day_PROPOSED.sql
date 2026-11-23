-- PROPOSED -- NOT APPLIED. Round 3, item 2 (file 62): cancelling approved leave takes its auto-filled rows out of timesheets, and half-day leave works end to end.
-- Records itself in supabase_migrations.schema_migrations as 20261112274000 (name leave_cancel_half_day). Apply AFTER file 61 (20261112272000).
--
-- 1. CANCEL. fn_cancel_leave_request(uuid, int, text) (live md5 b0ff243426a780d55a7cdf80b30f34e7 -> b6f245e80902a685952d624f85737e2b) now also calls the new fn_timesheet_unfill_leave for an APPROVED request:
--    * rows the approval wrote (found by wfo_timesheet_entry.leave_request_id, file 61, never by matching text) are DELETED from draft and rejected sheets;
--    * a submitted or approved sheet is left alone and FLAGGED (reason CANCEL_SHEET_SUBMITTED / CANCEL_SHEET_APPROVED), shown by fn_my_timesheet like the other flags;
--    * flags the approval had written for that request (rows that could not be added) are removed, because they no longer apply.
--    The result carries timesheet_flags. A pending request never wrote rows, so nothing changes for it. The ledger reversal is unchanged.
--    Not covered: a timesheet already APPROVED with the cancelled day on it wrote no usage for that day (the request covered it); after the cancel nothing deducts it. It is flagged; HR reopens the week and the
--    approval then writes the usage (file 61).
-- 2. HALF DAY. The live fn_submit_my_leave_request (6 arguments) stores days = 0.5 for a half day, but wfo_leave_request carries CHECK (days = trunc(days)), which REFUSES 0.5: a half-day request cannot be saved today.
--    This file replaces that check with: whole days, or exactly 0.5 when half_day_flag is set. Approval then deducts -0.5 (it deducts -days), cancel reverses +0.5, and fn_timesheet_autofill_leave (file 61, md5
--    0905904af1bafe61220024042cc17fee -> 34178fcc99aae0266461f9066c0e4f1a) writes half of the day's hours (4 of 8) for first_half or second_half. A day that already has other hours gets what fits under the 8-hour cap.
-- 3. wfo_timesheet_leave_flag.reason gains CANCEL_SHEET_SUBMITTED and CANCEL_SHEET_APPROVED (the old check is saved and restored by the rollback).
-- The replaced definitions and the two old checks are saved in wfo.c62_backup. Errors: as before.

begin;

do $preflight$
declare v_n integer;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112274000') then
    raise exception 'HALF_DRIFT: ledger row 20261112274000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112272000') then
    raise exception 'HALF_DRIFT: file 61 (ledger 20261112272000) is not applied; apply it first. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_cancel_leave_request(uuid,integer,text)')) is distinct from 'b0ff243426a780d55a7cdf80b30f34e7' then
    raise exception 'HALF_DRIFT: the stored body of fn_cancel_leave_request is not the one this file was written against (md5 b0ff243426a780d55a7cdf80b30f34e7). Send the live definition. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_timesheet_autofill_leave(uuid)')) is distinct from '0905904af1bafe61220024042cc17fee' then
    raise exception 'HALF_DRIFT: fn_timesheet_autofill_leave is not the file-61 body. Nothing was changed.';
  end if;
  select count(*) into v_n from pg_constraint c where c.conrelid = 'wfo.wfo_leave_request'::regclass and c.contype = 'c' and pg_get_constraintdef(c.oid) like '%trunc(days)%';
  if v_n <> 1 then raise exception 'HALF_DRIFT: expected exactly one whole-days check on wfo_leave_request, found %. Nothing was changed.', v_n; end if;
  select count(*) into v_n from pg_constraint c where c.conrelid = 'wfo.wfo_timesheet_leave_flag'::regclass and c.contype = 'c' and pg_get_constraintdef(c.oid) like '%SHEET_SUBMITTED%';
  if v_n <> 1 then raise exception 'HALF_DRIFT: expected exactly one reason check on wfo_timesheet_leave_flag, found %. Nothing was changed.', v_n; end if;
end $preflight$;

create table wfo.c62_backup (kind text not null, name text not null, def text not null);
revoke all on table wfo.c62_backup from public, anon, authenticated;
insert into wfo.c62_backup (kind, name, def)
select 'function', v.sig, pg_get_functiondef(to_regprocedure(v.sig)) from (values ('wfo.fn_cancel_leave_request(uuid,integer,text)'), ('wfo.fn_timesheet_autofill_leave(uuid)')) v (sig);
insert into wfo.c62_backup (kind, name, def)
select 'days_check', c.conname, pg_get_constraintdef(c.oid) from pg_constraint c where c.conrelid = 'wfo.wfo_leave_request'::regclass and c.contype = 'c' and pg_get_constraintdef(c.oid) like '%trunc(days)%';
insert into wfo.c62_backup (kind, name, def)
select 'flag_check', c.conname, pg_get_constraintdef(c.oid) from pg_constraint c where c.conrelid = 'wfo.wfo_timesheet_leave_flag'::regclass and c.contype = 'c' and pg_get_constraintdef(c.oid) like '%SHEET_SUBMITTED%';

do $swap$
declare r record;
begin
  for r in select name, kind from wfo.c62_backup where kind in ('days_check', 'flag_check') loop
    execute format('alter table %s drop constraint %I', case r.kind when 'days_check' then 'wfo.wfo_leave_request' else 'wfo.wfo_timesheet_leave_flag' end, r.name);
  end loop;
end $swap$;
alter table wfo.wfo_leave_request add constraint wfo_leave_request_days_whole_or_half_chk check (days = trunc(days) or (half_day_flag is not null and days = 0.5));
alter table wfo.wfo_timesheet_leave_flag add constraint wfo_timesheet_leave_flag_reason_chk check (reason in ('SHEET_SUBMITTED', 'SHEET_APPROVED', 'DAY_FULL', 'CANCEL_SHEET_SUBMITTED', 'CANCEL_SHEET_APPROVED'));

create function wfo.fn_timesheet_unfill_leave(p_leave_request_id uuid) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare v_req wfo.wfo_leave_request; v_e record; v_ts wfo.wfo_timesheet; v_flags jsonb := '[]'::jsonb; v_reason text;
begin
  select * into v_req from wfo.wfo_leave_request where leave_request_id = p_leave_request_id;
  if not found then return v_flags; end if;
  delete from wfo.wfo_timesheet_leave_flag where leave_request_id = p_leave_request_id and reason in ('SHEET_SUBMITTED', 'SHEET_APPROVED', 'DAY_FULL');
  -- 11 Nov (owner): rows are found by the request they were written from (wfo_timesheet_entry.leave_request_id, file 61), never by matching text, so an hours row the employee typed with the same words is left alone.
  for v_e in
    select e.entry_id, e.timesheet_id, e.work_date from wfo.wfo_timesheet_entry e
     where e.leave_request_id = v_req.leave_request_id
     order by e.work_date
  loop
    select * into v_ts from wfo.wfo_timesheet t where t.timesheet_id = v_e.timesheet_id for update;
    if v_ts.status in ('draft', 'rejected') then
      delete from wfo.wfo_timesheet_entry where entry_id = v_e.entry_id;
    else
      v_reason := case v_ts.status when 'submitted' then 'CANCEL_SHEET_SUBMITTED' else 'CANCEL_SHEET_APPROVED' end;
      insert into wfo.wfo_timesheet_leave_flag (organization_id, employee_id, leave_request_id, week_start, work_date, reason)
      values (v_req.organization_id, v_req.employee_id, v_req.leave_request_id, v_ts.week_start, v_e.work_date, v_reason) on conflict do nothing;
      v_flags := v_flags || jsonb_build_array(jsonb_build_object('week_start', v_ts.week_start, 'work_date', v_e.work_date, 'reason', v_reason));
    end if;
  end loop;
  return v_flags;
end
$f$;
revoke all on function wfo.fn_timesheet_unfill_leave(uuid) from public, anon, authenticated;

create or replace function wfo.fn_cancel_leave_request(p_leave_request_id uuid, p_expected_revision integer, p_reason text default null) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org    bigint;
  v_caller uuid;
  v_req    wfo.wfo_leave_request;
  v_owner  boolean;
  v_hr     boolean;
  v_flags  jsonb := '[]'::jsonb;
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;

  select * into v_req from wfo.wfo_leave_request where organization_id = v_org and leave_request_id = p_leave_request_id for update;
  if not found then raise exception 'Leave request not found.' using errcode = 'P0002'; end if;
  v_caller := wfo.fn_current_employee_id();
  v_owner := v_caller is not null and v_req.employee_id = v_caller
             and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_LEAVE'], 'UPDATE');
  v_hr := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LEAVE'], 'UPDATE');
  if not (v_owner or v_hr) then
    raise exception 'Not authorized to cancel this leave request.' using errcode = '42501';
  end if;
  if v_req.status not in ('pending', 'approved') then
    raise exception 'Only pending or approved leave can be cancelled (this one is %).', v_req.status using errcode = '55000';
  end if;
  if p_expected_revision is distinct from v_req.revision_number then
    raise exception 'This leave request has changed (now revision %); reload and try again.', v_req.revision_number using errcode = '40001';
  end if;
  if v_req.status = 'approved' and not v_hr and v_req.start_date <= current_date then
    raise exception 'Approved leave that has already started can only be cancelled by HR.' using errcode = '55000';
  end if;
  if not v_owner and btrim(coalesce(p_reason, '')) = '' then
    raise exception 'A reason is required to cancel another employee''s leave.' using errcode = '23514';
  end if;

  if v_req.status = 'approved' then
    perform pg_advisory_xact_lock(hashtextextended('wfo.leave:' || v_req.employee_id::text, 0));
    insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount, leave_request_id, leave_policy_id)
    values (v_org, v_req.employee_id, v_req.leave_type_id, v_req.leave_year, 'USAGE_REVERSAL', v_req.days, v_req.leave_request_id, v_req.leave_policy_id);
  end if;
  update wfo.wfo_leave_request
     set status = 'cancelled', cancelled_at = now(), cancelled_by = auth.uid(), cancellation_reason = nullif(btrim(p_reason), ''),
         revision_number = revision_number + 1
   where leave_request_id = v_req.leave_request_id;
  -- File 62 (addendum 2): the leave rows this request wrote into timesheets are taken out of draft and rejected sheets; a submitted or approved sheet is flagged.
  if v_req.status = 'approved' then v_flags := wfo.fn_timesheet_unfill_leave(v_req.leave_request_id); end if;
  return jsonb_build_object('leave_request_id', v_req.leave_request_id, 'status', 'cancelled', 'revision_number', v_req.revision_number + 1,
                            'reversed_days', case when v_req.status = 'approved' then v_req.days else 0 end, 'timesheet_flags', v_flags);
end 
$f$;

create or replace function wfo.fn_timesheet_autofill_leave(p_leave_request_id uuid) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_req wfo.wfo_leave_request; v_cal wfo.wfo_holiday_calendar; v_type text; v_day record; v_ts wfo.wfo_timesheet; v_flags jsonb := '[]'::jsonb;
  v_existing numeric; v_hours numeric; v_dayh numeric; c_max constant numeric := 8; v_reason text;
begin
  select * into v_req from wfo.wfo_leave_request where leave_request_id = p_leave_request_id;
  if not found or v_req.status <> 'approved' then return v_flags; end if;
  select * into v_cal from wfo.wfo_holiday_calendar where holiday_calendar_id = v_req.holiday_calendar_id;
  select lt.leave_type_name into v_type from wfo.wfo_leave_type lt where lt.leave_type_id = v_req.leave_type_id;
  -- File 62: a half-day request (half_day_flag first_half or second_half, a single day) writes half of the day's hours; the request's own deduction is 0.5 day, so the two agree.
  v_dayh := wfo.fn_timesheet_leave_day_hours(v_req.organization_id) * case when v_req.half_day_flag is not null then 0.5 else 1 end;
  for v_day in
    select g.d::date as d, (g.d::date - (extract(isodow from g.d)::integer - 1)) as wk
      from generate_series(v_req.start_date, v_req.end_date, interval '1 day') g(d)
     where not (extract(isodow from g.d)::smallint = any (v_cal.weekend_days))
       and not exists (select 1 from wfo.wfo_holiday h where h.organization_id = v_req.organization_id and h.holiday_calendar_id = v_cal.holiday_calendar_id and h.holiday_date = g.d::date and h.is_active and not h.is_optional)
     order by g.d
  loop
    select * into v_ts from wfo.wfo_timesheet t where t.organization_id = v_req.organization_id and t.employee_id = v_req.employee_id and t.week_start = v_day.wk for update;
    if not found then
      insert into wfo.wfo_timesheet (organization_id, employee_id, week_start, status) values (v_req.organization_id, v_req.employee_id, v_day.wk, 'draft') returning * into v_ts;
    end if;
    if v_ts.status not in ('draft', 'rejected') then
      v_reason := case v_ts.status when 'submitted' then 'SHEET_SUBMITTED' else 'SHEET_APPROVED' end;
      insert into wfo.wfo_timesheet_leave_flag (organization_id, employee_id, leave_request_id, week_start, work_date, reason)
      values (v_req.organization_id, v_req.employee_id, v_req.leave_request_id, v_day.wk, v_day.d, v_reason) on conflict do nothing;
      v_flags := v_flags || jsonb_build_array(jsonb_build_object('week_start', v_day.wk, 'work_date', v_day.d, 'reason', v_reason));
      continue;
    end if;
    if exists (select 1 from wfo.wfo_timesheet_entry e where e.timesheet_id = v_ts.timesheet_id and e.row_kind = 'leave' and e.work_date = v_day.d and e.leave_type_id = v_req.leave_type_id) then continue; end if;
    select coalesce(sum(e.hours), 0) into v_existing from wfo.wfo_timesheet_entry e where e.organization_id = v_req.organization_id and e.employee_id = v_req.employee_id and e.work_date = v_day.d;
    v_hours := least(v_dayh, c_max - v_existing);
    if v_hours <= 0 then
      insert into wfo.wfo_timesheet_leave_flag (organization_id, employee_id, leave_request_id, week_start, work_date, reason)
      values (v_req.organization_id, v_req.employee_id, v_req.leave_request_id, v_day.wk, v_day.d, 'DAY_FULL') on conflict do nothing;
      v_flags := v_flags || jsonb_build_array(jsonb_build_object('week_start', v_day.wk, 'work_date', v_day.d, 'reason', 'DAY_FULL'));
      continue;
    end if;
    insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, project_id, row_kind, work_date, hours, description, is_billable, leave_type_id, leave_request_id)
    values (v_ts.timesheet_id, v_req.organization_id, v_req.employee_id, null, 'leave', v_day.d, v_hours, 'Approved leave: ' || v_type, false, v_req.leave_type_id, v_req.leave_request_id);
  end loop;
  return v_flags;
end
$f$;

do $postcheck$
begin
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_cancel_leave_request(uuid,integer,text)')) is distinct from 'b6f245e80902a685952d624f85737e2b'
     or (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_timesheet_autofill_leave(uuid)')) is distinct from '34178fcc99aae0266461f9066c0e4f1a' then
    raise exception 'HALF_POSTCHECK: a replaced body is not the text this file installs. Rolling back.';
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_timesheet_unfill_leave(uuid)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_timesheet_autofill_leave(uuid)', 'execute') then
    raise exception 'HALF_POSTCHECK: a helper is callable by users. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112274000', 'leave_cancel_half_day');

commit;
