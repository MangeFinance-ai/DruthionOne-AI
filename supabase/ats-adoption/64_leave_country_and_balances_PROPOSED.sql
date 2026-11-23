-- PROPOSED -- NOT APPLIED. Round 4, item D (file 64): the country behind leave policies and holiday calendars, and ONE function that computes leave balances.
-- Records itself in supabase_migrations.schema_migrations as 20261112276000 (name leave_country_and_balances). Apply AFTER file 41 (wfo_employee.legal_entity_uuid) and after the files already live; it needs no other file of this program.
--
-- WHY: fn_leave_resolve_request takes the employee's country from the WORK LOCATION only. In production no employee has a work location (DB-FACTS, 11 Nov: DTS LLC has 3 employees, none with one), so every employee resolved to "no country" and
--   only country-less policies and calendars could match. The owner asked for: work location country, else the employee's LEGAL ENTITY's country (files 41 and 63), else the organization's default country.
-- WHAT CHANGES FOR AN EXISTING EMPLOYEE: with no work location the employee used to match only policies and calendars that name NO country. Now they ALSO match the policy and calendar of their entity's country, or (no entity) of the organization's
--   country; a country-specific policy still beats a country-less one (the specificity order is unchanged). Production (11 Nov 2026) has 7 leave types, 3 policies and 3 holiday calendars (test data in orgs 180, 181 and 221), so org 221's country-1 policy and calendar now match through the organization's default country.
--
-- REPLACES ONE function behind a drift guard (md5 of pg_get_functiondef, read from production on 11 Nov 2026): wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean) 91bcd2fac399d65dec600c63f743020b. Only the country lines changed;
--   the rest of the body is the live text (the old definition is saved in wfo.c64_backup for the rollback). Its ACL (postgres only) is unchanged by CREATE OR REPLACE.
-- NEW OBJECTS (both revoked from every user role; they are called by other SECURITY DEFINER functions):
--   wfo.fn_leave_employee_country(org, employee) returns bigint     work location country -> legal entity country -> organization country -> NULL.
--   wfo.fn_leave_balance_rows(org, year, employee, entity, type)    one row per active employee and active leave type: the policy in force (same specificity order as fn_leave_resolve_request), entitled, used, pending, balance and available.
--                                                                   balance = ledger sum + the policy's annual entitlement until an ENTITLEMENT row exists (exactly the resolver's rule); available = balance - pending requests.
--                                                                   File 65 (My Leave) and file 66 (Leave Administration) read it, so the screens and the resolver agree. The policy is the one in force TODAY for the current year, or on 1 January for any other year (a guess).
-- Errors: none new; the replaced function keeps its own.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112276000') then
    raise exception 'LCB_DRIFT: ledger row 20261112276000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112100000') then
    raise exception 'LCB_DRIFT: file 41 (ledger 20261112100000) is not applied; apply it first. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'legal_entity_uuid')
     or not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'legal_entity' and column_name = 'country_id') then
    raise exception 'LCB_DRIFT: wfo_employee.legal_entity_uuid or mfin.legal_entity.country_id is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'organization' and column_name = 'country_id')
     or to_regclass('admin.organization_location') is null then
    raise exception 'LCB_DRIFT: admin.organization.country_id or admin.organization_location is missing. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)') is null then
    raise exception 'LCB_DRIFT: wfo.fn_leave_resolve_request does not exist. Nothing was changed.';
  end if;
  if md5(pg_get_functiondef(to_regprocedure('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)'))) <> '91bcd2fac399d65dec600c63f743020b' then
    raise exception 'LCB_DRIFT: wfo.fn_leave_resolve_request is not the body this file was written against (md5 91bcd2fac399d65dec600c63f743020b). Send the live definition again. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_leave_employee_country(bigint,uuid)') is not null or to_regprocedure('wfo.fn_leave_balance_rows(bigint,integer,uuid,uuid,uuid)') is not null or to_regclass('wfo.c64_backup') is not null then
    raise exception 'LCB_DRIFT: an object this file creates already exists. Nothing was changed.';
  end if;
end $preflight$;

create table wfo.c64_backup (name text primary key, def text not null);
revoke all on table wfo.c64_backup from public, anon, authenticated;
insert into wfo.c64_backup values ('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)', pg_get_functiondef(to_regprocedure('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)')));

create function wfo.fn_leave_employee_country(p_org bigint, p_employee_id uuid) returns bigint
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'mfin', 'admin', 'pg_temp' as $f$
declare v_loc uuid; v_ent uuid; v_country bigint;   -- work_location_id and organization_location.id are uuid in production (checked 11 Nov)
begin
  select e.work_location_id, e.legal_entity_uuid into v_loc, v_ent from wfo.wfo_employee e where e.organization_id = p_org and e.employee_id = p_employee_id;
  if v_loc is not null then
    select ol.country_id into v_country from admin.organization_location ol where ol.id = v_loc;
  end if;
  if v_country is null and v_ent is not null then
    select le.country_id into v_country from mfin.legal_entity le where le.id = v_ent and le.organization_id = p_org;
  end if;
  if v_country is null then
    select o.country_id into v_country from admin.organization o where o.organization_id = p_org;
  end if;
  return v_country;
end
$f$;
revoke all on function wfo.fn_leave_employee_country(bigint, uuid) from public, anon, authenticated;

create function wfo.fn_leave_balance_rows(p_org bigint, p_year integer, p_employee_id uuid default null, p_entity uuid default null, p_type uuid default null)
returns table (employee_id uuid, leave_type_id uuid, leave_year integer, policy_id uuid, has_policy boolean, allow_negative boolean, entitled numeric, used numeric, pending numeric, balance numeric, available numeric)
language sql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp' as $f$
  with asof as (select case when p_year = extract(year from current_date)::integer then current_date else make_date(p_year, 1, 1) end as d),
  emp as (select e.employee_id as eid, e.employment_type as etype, wfo.fn_leave_employee_country(e.organization_id, e.employee_id) as country
            from wfo.wfo_employee e
           where e.organization_id = p_org and e.employment_status in ('active', 'on_leave', 'on_notice')
             and (p_employee_id is null or e.employee_id = p_employee_id) and (p_entity is null or e.legal_entity_uuid = p_entity)),
  typ as (select t.leave_type_id as tid from wfo.wfo_leave_type t where t.organization_id = p_org and t.is_active and (p_type is null or t.leave_type_id = p_type)),
  pairs as (select e.eid, e.etype, e.country, t.tid from emp e cross join typ t),
  pol as (select distinct on (x.eid, x.tid) x.eid, x.tid, p.leave_policy_id as pid, p.allow_negative as neg, p.annual_entitlement as ent
            from pairs x
            join wfo.wfo_leave_policy p on p.organization_id = p_org and p.leave_type_id = x.tid
                 and (p.country_id is null or p.country_id = x.country) and (p.employment_type is null or p.employment_type = x.etype)
                 and p.effective_from <= (select d from asof) and (p.effective_to is null or p.effective_to >= (select d from asof))
           order by x.eid, x.tid, ((case when p.country_id is not null then 2 else 0 end) + (case when p.employment_type is not null then 1 else 0 end)) desc, p.effective_from desc),
  led as (select l.employee_id as eid, l.leave_type_id as tid, sum(l.amount) as bal, bool_or(l.entry_type = 'ENTITLEMENT') as has_ent,
                 coalesce(-sum(l.amount) filter (where l.entry_type in ('USAGE', 'USAGE_REVERSAL')), 0) as used
            from wfo.wfo_leave_ledger l where l.organization_id = p_org and l.leave_year = p_year group by 1, 2),
  pen as (select r.employee_id as eid, r.leave_type_id as tid, sum(r.days) as d from wfo.wfo_leave_request r
           where r.organization_id = p_org and r.leave_year = p_year and r.status = 'pending' group by 1, 2),
  calc as (select x.eid, x.tid, pol.pid, pol.neg,
                  coalesce(led.bal, 0) + case when coalesce(led.has_ent, false) then 0 else coalesce(pol.ent, 0) end as bal,
                  coalesce(led.used, 0) as used, coalesce(pen.d, 0) as pending
             from pairs x left join pol on pol.eid = x.eid and pol.tid = x.tid left join led on led.eid = x.eid and led.tid = x.tid left join pen on pen.eid = x.eid and pen.tid = x.tid)
  select c.eid, c.tid, p_year, c.pid, c.pid is not null, coalesce(c.neg, false), c.bal + c.used, c.used, c.pending, c.bal, c.bal - c.pending from calc c
$f$;
revoke all on function wfo.fn_leave_balance_rows(bigint, integer, uuid, uuid, uuid) from public, anon, authenticated;

create or replace function wfo.fn_leave_resolve_request(p_org bigint, p_employee_id uuid, p_leave_type_id uuid, p_start date, p_end date, p_exclude_request_id uuid, p_check_notice boolean, OUT o_leave_policy_id uuid, OUT o_holiday_calendar_id uuid, OUT o_leave_year integer, OUT o_working_days numeric, OUT o_leave_type_code text, OUT o_allow_negative boolean, OUT o_balance numeric, OUT o_pending_days numeric, OUT o_available numeric)
 returns record
 language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp'
as $f$
declare
  v_emp       record;
  v_type      wfo.wfo_leave_type;
  v_country   bigint;
  v_pol       record;
  v_ties      integer;
  v_cal       wfo.wfo_holiday_calendar;
  v_end_year  integer;
  v_entitled  boolean;
begin
  if p_start is null or p_end is null then
    raise exception 'start_date and end_date are required.' using errcode = '22023';
  end if;
  if p_end < p_start then
    raise exception 'end_date cannot be before start_date.' using errcode = '23514';
  end if;
  if p_end - p_start > 366 then
    raise exception 'A leave request cannot span more than a year.' using errcode = '23514';
  end if;

  select e.employee_id, e.employment_type, e.employment_status, e.hire_date, e.work_location_id into v_emp
  from wfo.wfo_employee e where e.organization_id = p_org and e.employee_id = p_employee_id;
  if not found then raise exception 'Employee not found in the active organization.' using errcode = 'P0002'; end if;
  if v_emp.employment_status not in ('active', 'on_leave', 'on_notice') then
    raise exception 'The employee is not eligible for leave (employment status %).', v_emp.employment_status using errcode = '23514';
  end if;
  if v_emp.hire_date is not null and p_start < v_emp.hire_date then
    raise exception 'Leave cannot start before the hire date (%).', v_emp.hire_date using errcode = '23514';
  end if;

  select * into v_type from wfo.wfo_leave_type where organization_id = p_org and leave_type_id = p_leave_type_id;
  if not found then raise exception 'Leave type not found.' using errcode = 'P0002'; end if;
  if not v_type.is_active then raise exception 'Leave type % is not active.', v_type.leave_type_code using errcode = '23514'; end if;
  o_leave_type_code := v_type.leave_type_code;
  if p_check_notice and p_start < current_date + v_type.min_notice_days then
    raise exception 'Leave type % needs % day(s) notice.', v_type.leave_type_code, v_type.min_notice_days using errcode = '23514';
  end if;

  -- Country (file 64, 11 Nov): the work location's country, else the employee's LEGAL ENTITY's country (file 41), else the organization's default country.
  -- One helper answers this for the policy, the holiday calendar and every balance read, so they cannot disagree.
  v_country := wfo.fn_leave_employee_country(p_org, p_employee_id);

  -- Policy: covering the whole request; most specific first; ties at the top are ambiguous.
  select p.leave_policy_id, p.allow_negative, p.year_start_month, p.annual_entitlement,
         (case when p.country_id is not null then 2 else 0 end) + (case when p.employment_type is not null then 1 else 0 end) as specificity
    into v_pol
    from wfo.wfo_leave_policy p
   where p.organization_id = p_org and p.leave_type_id = p_leave_type_id
     and (p.country_id is null or p.country_id = v_country)
     and (p.employment_type is null or p.employment_type = v_emp.employment_type)
     and p.effective_from <= p_start and (p.effective_to is null or p.effective_to >= p_end)
   order by specificity desc, p.effective_from desc
   limit 1;
  if not found then
    raise exception 'No leave policy for % covers % to % for this employee.', v_type.leave_type_code, p_start, p_end using errcode = '23514';
  end if;
  select count(*) into v_ties
    from wfo.wfo_leave_policy p
   where p.organization_id = p_org and p.leave_type_id = p_leave_type_id
     and (p.country_id is null or p.country_id = v_country)
     and (p.employment_type is null or p.employment_type = v_emp.employment_type)
     and p.effective_from <= p_start and (p.effective_to is null or p.effective_to >= p_end)
     and (case when p.country_id is not null then 2 else 0 end) + (case when p.employment_type is not null then 1 else 0 end) = v_pol.specificity;
  if v_ties > 1 then
    raise exception 'More than one leave policy for % matches this employee equally; the configuration must be corrected.', v_type.leave_type_code using errcode = '23514';
  end if;
  o_leave_policy_id := v_pol.leave_policy_id;
  o_allow_negative := v_pol.allow_negative;

  o_leave_year := extract(year from p_start)::integer - case when extract(month from p_start) < v_pol.year_start_month then 1 else 0 end;
  v_end_year   := extract(year from p_end)::integer - case when extract(month from p_end) < v_pol.year_start_month then 1 else 0 end;
  if v_end_year <> o_leave_year then
    raise exception 'A leave request cannot cross the leave-year boundary; split it into two requests.' using errcode = '23514';
  end if;

  -- Calendar: the employee's country calendar (same country as above), else a calendar with no country.
  select * into v_cal from wfo.wfo_holiday_calendar c
   where c.organization_id = p_org and c.is_active and (c.country_id = v_country or c.country_id is null)
   order by (c.country_id is not null) desc
   limit 1;
  if not found then
    raise exception 'No active holiday calendar applies to this employee; configure one first.' using errcode = '23514';
  end if;
  o_holiday_calendar_id := v_cal.holiday_calendar_id;

  select count(*) into o_working_days
    from generate_series(p_start, p_end, interval '1 day') as g(d)
   where not (extract(isodow from g.d)::smallint = any (v_cal.weekend_days))
     and not exists (select 1 from wfo.wfo_holiday h
                      where h.organization_id = p_org and h.holiday_calendar_id = v_cal.holiday_calendar_id
                        and h.holiday_date = g.d::date and h.is_active and not h.is_optional);
  if o_working_days = 0 then
    raise exception 'The requested period contains no working days.' using errcode = '23514';
  end if;
  if v_type.max_consecutive_days is not null and o_working_days > v_type.max_consecutive_days then
    raise exception 'Leave type % allows at most % consecutive working day(s); % requested.', v_type.leave_type_code,
      v_type.max_consecutive_days, o_working_days using errcode = '23514';
  end if;

  -- Balance: ledger + the policy's up-front entitlement until it has been written to the ledger.
  select coalesce(sum(l.amount), 0), coalesce(bool_or(l.entry_type = 'ENTITLEMENT'), false) into o_balance, v_entitled
    from wfo.wfo_leave_ledger l
   where l.organization_id = p_org and l.employee_id = p_employee_id and l.leave_type_id = p_leave_type_id and l.leave_year = o_leave_year;
  if not v_entitled then o_balance := o_balance + v_pol.annual_entitlement; end if;
  select coalesce(sum(r.days), 0) into o_pending_days
    from wfo.wfo_leave_request r
   where r.organization_id = p_org and r.employee_id = p_employee_id and r.leave_type_id = p_leave_type_id
     and r.leave_year = o_leave_year and r.status = 'pending' and r.leave_request_id is distinct from p_exclude_request_id;
  o_available := o_balance - o_pending_days;
end
$f$;

do $postcheck$
begin
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)')) is distinct from '8a50958973ed099b5e86d4634e4e1983' then
    raise exception 'LCB_POSTCHECK: the replaced body is not the text this file installs. Rolling back.';
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_leave_employee_country(bigint,uuid)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_leave_balance_rows(bigint,integer,uuid,uuid,uuid)', 'execute')
     or has_function_privilege('authenticated', 'wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)', 'execute') then
    raise exception 'LCB_POSTCHECK: a leave helper is callable by users. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112276000', 'leave_country_and_balances');

commit;
