/* global process */
// Shared stand-in for the timesheet and leave tests (files 61 and 62): a PGlite database that looks like the live wfo/admin tables, with placeholder OLD functions whose md5s replace the live ones named in a file under test.
import crypto from 'node:crypto'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
export const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
export const ME = u(901), BOSS = u(902), HR = u(903), PAYROLL_ONLY = u(904), E_ME = u(1), E_BOSS = u(2), E_HR = u(3)
export const as = (db, who, today = '2026-11-11') => db.exec(`set test.uid='${who}'; set test.org='181'; set test.today='${today}'`)
export function standIn(F0) {
// ---- the live md5s named in the file, swapped for the stand-in's own
const md5 = (s) => crypto.createHash('md5').update(s).digest('hex')
const OLD = { guard: 'f59b39a20c7adcbef8f186532b818a8e', replace: '410e7abed2bdecb67c1eaeeab445a2a4', submit: 'd6822816cb0dd53466001ec552caf82e', decide: '925816b0b38ff4e2cc36bbab8465592c', mine: '20055baa5df1b610bfc800a63eaaa097' }
const bodyOf = (name) => { const m = F0.match(new RegExp(`create or replace function wfo\\.${name}\\([^$]*\\$f\\$([\\s\\S]*?)\\$f\\$;`)); return m[1] }
const guardNew = bodyOf('fn_wfo_timesheet_guard')
const guardOld = guardNew.replace(", ('submitted','draft'), ('approved','draft')", '').replace(/ {4}if old\.status in \('submitted', 'approved'\) then\n {6}new\.decided_at := null;[^\n]*\n {4}end if;\n/, '')
const placeholders = { replace: 'select 0::numeric', submit: `select null::jsonb`, decide: `select null::jsonb`, mine: `select null::jsonb` }
const oldMd5 = { guard: md5(guardOld), replace: md5(placeholders.replace), submit: md5(placeholders.submit), decide: md5(placeholders.decide), mine: md5(placeholders.mine) }
let F = F0
for (const k of Object.keys(OLD)) F = F.split(OLD[k]).join(oldMd5[k])
const newMd5 = { guard: md5(guardNew), replace: md5(bodyOf('fn_replace_timesheet_entries')), submit: md5(bodyOf('fn_submit_my_timesheet')), decide: md5(bodyOf('fn_decide_leave_request')), mine: md5(bodyOf('fn_my_timesheet')) }

async function fresh({ withLeaveRow = false } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated; create role service_role;
    create schema admin; create schema wfo; create schema mfin; create schema auth; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select true $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create table admin.grants (uid uuid, iface text, priv text);
    insert into admin.grants values ('${ME}','WFO_MY_TIMESHEET','READ'),('${ME}','WFO_MY_TIMESHEET','UPDATE'),('${BOSS}','WFO_MY_TIMESHEET','READ'),('${BOSS}','WFO_MY_TIMESHEET','UPDATE'),
      ('${HR}','WFO_HR_TIMESHEET','APPROVE'),('${HR}','WFO_MY_TIMESHEET','READ'),('${HR}','WFO_MY_TIMESHEET','UPDATE'),('${HR}','WFO_HR_LEAVE','APPROVE'),('${BOSS}','WFO_TEAM_LEAVE','APPROVE'),('${PAYROLL_ONLY}','WFO_MY_TIMESHEET','READ');
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$ select exists (select 1 from admin.grants g where g.uid = auth.uid() and g.iface = any($2) and g.priv = $3) $$;
    create function wfo.fn_timesheet_local_date(p_org bigint, p_at timestamptz) returns date language sql as $$ select coalesce(nullif(current_setting('test.today', true), ''), (p_at at time zone 'UTC')::date::text)::date $$;
    create function wfo.fn_timesheet_submit_from(p_week_start date) returns date language sql as $$ select p_week_start + 4 $$;
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, auth_user_id uuid, employment_status text default 'active', manager_employee_id uuid, employment_type text default 'employee', hire_date date, work_location_id uuid);
    insert into wfo.wfo_employee (employee_id, organization_id, auth_user_id, manager_employee_id) values ('${E_ME}', 181, '${ME}', '${E_BOSS}'), ('${E_BOSS}', 181, '${BOSS}', null), ('${E_HR}', 181, '${HR}', null);
    create function wfo.fn_current_employee_id() returns uuid language sql stable as $$ select employee_id from wfo.wfo_employee where auth_user_id = auth.uid() limit 1 $$;
    create table wfo.wfo_timesheet (timesheet_id uuid primary key default gen_random_uuid(), organization_id bigint not null, employee_id uuid not null, week_start date not null, status text not null default 'draft', total_hours numeric not null default 0, note text,
      submitted_at timestamptz, decided_at timestamptz, rejection_reason text, created_at timestamptz default now(), updated_at timestamptz default now(), revision_number integer not null default 1, submitted_by_auth_user_id uuid, decided_by_auth_user_id uuid,
      unique (organization_id, timesheet_id, employee_id), unique (organization_id, employee_id, week_start));
    create table wfo.wfo_timesheet_entry (entry_id uuid primary key default gen_random_uuid(), timesheet_id uuid not null, organization_id bigint not null, employee_id uuid not null, project_id uuid, work_date date not null, hours numeric not null,
      description text, is_billable boolean not null default false, created_at timestamptz default now(), row_kind text not null default 'project',
      constraint hrs check (hours > 0 and hours <= 24), constraint kind check (row_kind in ('project','internal','leave','holiday','training','bench','other')),
      constraint proj check ((project_id is null and row_kind <> 'project') or (project_id is not null and row_kind = 'project')),
      foreign key (organization_id, timesheet_id, employee_id) references wfo.wfo_timesheet (organization_id, timesheet_id, employee_id) on delete cascade);
    create table wfo.wfo_timesheet_history (history_id uuid primary key default gen_random_uuid(), organization_id bigint, timesheet_id uuid, employee_id uuid, event_type text, from_status text, to_status text, total_hours numeric, revision_number integer, reason text, actor_auth_user_id uuid, occurred_at timestamptz default now());
    create table wfo.wfo_leave_type (leave_type_id uuid primary key default gen_random_uuid(), organization_id bigint, leave_type_code text, leave_type_name text, is_paid boolean default true, is_active boolean default true, min_notice_days integer default 0, max_consecutive_days integer);
    create table wfo.wfo_leave_policy (leave_policy_id uuid primary key default gen_random_uuid(), organization_id bigint, leave_type_id uuid, country_id bigint, employment_type text, effective_from date, effective_to date, annual_entitlement numeric, carry_forward_max numeric default 0, allow_negative boolean default false, year_start_month smallint default 1);
    create table wfo.wfo_holiday_calendar (holiday_calendar_id uuid primary key default gen_random_uuid(), organization_id bigint, country_id bigint, weekend_days int[] default '{6,7}', is_active boolean default true);
    create table wfo.wfo_holiday (holiday_id uuid primary key default gen_random_uuid(), organization_id bigint, holiday_calendar_id uuid, holiday_date date, holiday_name text, is_optional boolean default false, is_active boolean default true);
    create table wfo.wfo_leave_request (leave_request_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, leave_type text default 'x', start_date date, end_date date, days numeric, reason text, status text default 'pending', decided_at timestamptz,
      decision_note text, leave_type_id uuid, leave_policy_id uuid, holiday_calendar_id uuid, leave_year integer, revision_number integer default 1, decided_by uuid, half_day_flag text, created_at timestamptz default now());
    create table wfo.wfo_leave_ledger (ledger_entry_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, leave_type_id uuid, leave_year integer, entry_type text not null, amount numeric not null, leave_request_id uuid, leave_policy_id uuid, reason text, created_at timestamptz default now(),
      constraint ledger_sign check (case entry_type when 'USAGE' then amount < 0 when 'EXPIRY' then amount < 0 when 'ADJUSTMENT' then amount <> 0 else amount > 0 end),
      constraint ledger_types check (entry_type in ('OPENING','ENTITLEMENT','CARRY_FORWARD','ADJUSTMENT','USAGE','USAGE_REVERSAL','EXPIRY')),
      constraint ledger_usage_request check ((entry_type = ANY (ARRAY['USAGE'::text, 'USAGE_REVERSAL'::text])) = (leave_request_id IS NOT NULL)));
    create table wfo.wfo_payroll_run (run_id uuid primary key default gen_random_uuid(), organization_id bigint, period_start date, period_end date, status text, approved_at timestamptz);
    create table wfo.wfo_employee_project (employee_project_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, project_id uuid, start_date date, end_date date, is_billable boolean default true, status text default 'active');
    create table mfin.project (id uuid primary key, organization_id bigint, project_code text, project_name text, billing_type_code text, lifecycle_status_code text default 'ACTIVE', customer_id uuid);
    create table mfin.customer (id uuid primary key, customer_name text);
    grant usage on schema wfo, mfin, admin to authenticated, anon;
    -- stand-in OLD functions
    create function wfo.fn_wfo_timesheet_guard() returns trigger language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$${guardOld}$f$;
    create function wfo.fn_replace_timesheet_entries(p_timesheet_id uuid, p_entries jsonb) returns numeric language sql security definer set search_path to 'wfo', 'pg_temp' as $f$${placeholders.replace}$f$;
    create function wfo.fn_submit_my_timesheet(p_week_start date) returns jsonb language sql security definer set search_path to 'wfo', 'pg_temp' as $f$${placeholders.submit}$f$;
    create function wfo.fn_decide_leave_request(p_leave_request_id uuid, p_decision text, p_expected_revision integer, p_reason text) returns jsonb language sql security definer set search_path to 'wfo', 'pg_temp' as $f$${placeholders.decide}$f$;
    create function wfo.fn_my_timesheet(p_week_start date) returns jsonb language sql security definer set search_path to 'wfo', 'pg_temp' as $f$${placeholders.mine}$f$;
    create trigger trg_wfo_timesheet_guard before insert or update on wfo.wfo_timesheet for each row execute function wfo.fn_wfo_timesheet_guard();
    create function wfo.fn_hist() returns trigger language plpgsql as $f$ begin if tg_op = 'UPDATE' and new.status is distinct from old.status then insert into wfo.wfo_timesheet_history (organization_id, timesheet_id, employee_id, event_type, from_status, to_status, revision_number) values (new.organization_id, new.timesheet_id, new.employee_id, case new.status when 'draft' then 'reopened' else new.status end, old.status, new.status, new.revision_number); end if; return null; end $f$;
    create trigger trg_hist after insert or update on wfo.wfo_timesheet for each row execute function wfo.fn_hist();
    create function wfo.fn_wfo_timesheet_entry_guard() returns trigger language plpgsql as $f$
    declare v_ts wfo.wfo_timesheet;
    begin
      select * into v_ts from wfo.wfo_timesheet where timesheet_id = coalesce(new.timesheet_id, old.timesheet_id) for update;
      if v_ts.status not in ('draft','rejected') then raise exception 'A % timesheet is locked.', v_ts.status using errcode = '55000'; end if;
      if tg_op = 'DELETE' then return old; end if;
      if new.work_date < v_ts.week_start or new.work_date > v_ts.week_start + 6 then raise exception 'Work date % is outside the week.', new.work_date using errcode = '23514'; end if;
      if new.description is null or btrim(new.description) = '' then raise exception 'Work summary required.' using errcode = '23514'; end if;
      return new;
    end $f$;
    create trigger trg_entry_guard before insert or update or delete on wfo.wfo_timesheet_entry for each row execute function wfo.fn_wfo_timesheet_entry_guard();
    create function wfo.fn_wfo_timesheet_daily_limit() returns trigger language plpgsql as $f$
    declare v_total numeric;
    begin
      select coalesce(sum(t.hours), 0) into v_total from wfo.wfo_timesheet_entry t where t.organization_id = new.organization_id and t.employee_id = new.employee_id and t.work_date = new.work_date;
      if v_total > 8 then raise exception 'A day can have at most 8 hours across all rows.' using errcode = '23514', hint = 'timesheet_daily_limit'; end if;
      return null;
    end $f$;
    create trigger trg_daily_limit after insert or update on wfo.wfo_timesheet_entry for each row execute function wfo.fn_wfo_timesheet_daily_limit();
    create function wfo.fn_leave_resolve_request(p_org bigint, p_employee_id uuid, p_leave_type_id uuid, p_start date, p_end date, p_exclude_request_id uuid, p_check_notice boolean,
      out o_leave_policy_id uuid, out o_holiday_calendar_id uuid, out o_leave_year integer, out o_working_days numeric, out o_leave_type_code text, out o_allow_negative boolean, out o_balance numeric, out o_pending_days numeric, out o_available numeric)
    language plpgsql as $f$
    declare v_pol record; v_cal wfo.wfo_holiday_calendar; v_ent boolean; v_type wfo.wfo_leave_type;
    begin
      select * into v_type from wfo.wfo_leave_type where leave_type_id = p_leave_type_id and organization_id = p_org;
      if not found then raise exception 'Leave type not found.' using errcode = 'P0002'; end if;
      select * into v_pol from wfo.wfo_leave_policy p where p.leave_type_id = p_leave_type_id and p.effective_from <= p_start and (p.effective_to is null or p.effective_to >= p_end) order by effective_from desc limit 1;
      if not found then raise exception 'No leave policy for % covers % to % for this employee.', v_type.leave_type_code, p_start, p_end using errcode = '23514'; end if;
      o_leave_policy_id := v_pol.leave_policy_id; o_allow_negative := v_pol.allow_negative; o_leave_type_code := v_type.leave_type_code; o_leave_year := extract(year from p_start)::integer;
      select * into v_cal from wfo.wfo_holiday_calendar where organization_id = p_org and is_active limit 1;
      o_holiday_calendar_id := v_cal.holiday_calendar_id;
      select count(*) into o_working_days from generate_series(p_start, p_end, interval '1 day') g(d) where not (extract(isodow from g.d)::smallint = any (v_cal.weekend_days))
        and not exists (select 1 from wfo.wfo_holiday h where h.holiday_calendar_id = v_cal.holiday_calendar_id and h.holiday_date = g.d::date and h.is_active and not h.is_optional);
      if o_working_days = 0 then raise exception 'The requested period contains no working days.' using errcode = '23514'; end if;
      select coalesce(sum(l.amount), 0), coalesce(bool_or(l.entry_type = 'ENTITLEMENT'), false) into o_balance, v_ent from wfo.wfo_leave_ledger l where l.employee_id = p_employee_id and l.leave_type_id = p_leave_type_id and l.leave_year = o_leave_year;
      if not v_ent then o_balance := o_balance + v_pol.annual_entitlement; end if;
      select coalesce(sum(r.days), 0) into o_pending_days from wfo.wfo_leave_request r where r.employee_id = p_employee_id and r.leave_type_id = p_leave_type_id and r.leave_year = o_leave_year and r.status = 'pending' and r.leave_request_id is distinct from p_exclude_request_id;
      o_available := o_balance - o_pending_days;
    end $f$;
    insert into wfo.wfo_holiday_calendar (organization_id) values (181);
  `)
  if (withLeaveRow) {
    await db.exec(`insert into wfo.wfo_timesheet (organization_id, employee_id, week_start) values (181, '${E_ME}', '2026-11-02'); insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours, description, row_kind) select timesheet_id, 181, employee_id, '2026-11-03', 8, 'x', 'leave' from wfo.wfo_timesheet`)
  }
  return db
}
const seed = async (db, { allowNeg = false, ent = 10 } = {}) => {
  await db.exec(`insert into wfo.wfo_leave_type (leave_type_id, organization_id, leave_type_code, leave_type_name) values ('${u(50)}', 181, 'AL', 'Annual leave'), ('${u(51)}', 181, 'SL', 'Sick leave');
    insert into wfo.wfo_leave_policy (organization_id, leave_type_id, effective_from, annual_entitlement, allow_negative) values (181, '${u(50)}', '2026-01-01', ${ent}, ${allowNeg}), (181, '${u(51)}', '2026-01-01', 5, false);`)
}
  return { fresh, seed, OLD, oldMd5, newMd5, bodyOf, F, md5 }
}
