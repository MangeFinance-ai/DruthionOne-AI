-- PROPOSED -- NOT APPLIED. Reports round (file 80): the Compliance report, wfo.fn_rpt_compliance and its core.
-- Records itself in supabase_migrations.schema_migrations as 20261112292000 (name wfo_rpt_compliance). Needs file 73 (ledger 20261112285000, the report foundation) applied first.
-- Contract: src/features/wfo/contracts/reports.contracts.ts (Report). Spec: docs/WFO-REPORTS.md sections 2 to 4.
--
-- WHAT IT ADDS (two functions, no table, no data change)
--   wfo.fn_rpt_compliance(p_filters jsonb default '{}')   PUBLIC. Calls wfo.fn_rpt_begin('COMPLIANCE') (28000 without a session, 42501 on must-change-password or without READ on WFO_RPT_COMPLIANCE), then the core.
--   wfo.fn_rpt_compliance_core(p_org, p_scope, p_caller, p_filters)   INTERNAL. Builds the Report JSON, checks no privilege (the dashboard, file 81, calls it after its own check). Revoked from users.
--
-- WHAT IT COUNTS (all as at TODAY: compliance is a state, not a period measure, so the period filter is echoed back but does not narrow anything and no KPI carries `previous`)
--   Employees are the people wfo.fn_rpt_people admits (organization, scope, entity/department/location filters), whatever their status (a leaver's open document still needs closing), except the leave-policy check, which is
--   for working employees only.
--   Documents: wfo.wfo_employee_document rows that carry a review status (the evidence documents; the two resume rows have none), SUPERSEDED excluded, status = true. This is exactly what the home card WFO_HR_DOC_COMPLIANCE
--   shows (loadCompliance in wfo-home.service.ts): awaiting review = SUBMITTED or UNDER_REVIEW; rejected = REJECTED; expiring in 30 days = ACCEPTED with expires_on from today to today + 30. The chart groups them as
--   Awaiting review / Accepted / Rejected / Expired.
--   Certifications: wfo.wfo_employee_certification, status = true. Expiring in 60 days = expiry_date from today to today + 60; expired = expiry_date before today. Chart certification_expiry = certificates by expiry month for the
--   next 12 months, plus one column "Already expired"; certificates with no expiry date are in `missing`.
--   Tasks: onboarding and offboarding tasks (wfo_lifecycle_task -> wfo_task, through wfo_employee_process) of processes NOT_STARTED, ACTIVE or PAUSED, by wfo_task.status (open, in_progress, blocked, done, cancelled).
--   Overdue = open, in_progress or blocked with due_date before today.
--   Employees without a leave policy = working employees for whom wfo.fn_leave_balance_rows(org, this year, employee) has no row with has_policy (the same test as fn_hr_home_summary in file 70).
--   Table = items needing action, most urgent first, capped at 200 rows (`truncated`): documents awaiting review or rejected or expiring in 30 days, certifications expiring in 60 days or expired, overdue tasks, working employees
--   with no leave policy, and (ORG scope only) the incomplete items of the workforce setup checklist (the five checks of fn_org_admin_home_summary, file 70, repeated here without its privilege test because the report call is
--   already authorized). Columns: employee, kind, item, due (expiry or due date), status.
--
-- PRIVACY: these are operational counts and a worklist, not sensitive demographics or pay, so the under-5 rule does not apply (a count of 2 expiring certificates is what the HR admin must act on). The worklist names the employee
-- and the item and returns no document content, file path, rejection reason or personal field. Charts that place certificates by expiry return `missing`.
-- Organization comes from the caller (fn_rpt_begin), never a parameter; every query filters organization_id and joins wfo.fn_rpt_people (scope + filters).
-- LIVE CHECK (12 Nov 2026): review_status values in use SUBMITTED, ACCEPTED, SUPERSEDED (check constraint also allows UNDER_REVIEW, REJECTED, EXPIRED); wfo_task.status check allows open, in_progress, blocked, done, cancelled;
-- wfo_employee_process.process_status allows NOT_STARTED, ACTIVE, PAUSED, COMPLETED, CANCELLED; every task in use has source LIFECYCLE; one certification exists.
-- ACL: public function authenticated yes, anon no; core authenticated no, anon no (service_role keeps execute). SECURITY DEFINER, pinned search_path.
-- Rollback: rollbacks/80_wfo_rpt_compliance_PROPOSED_rollback.sql. Verify: 80_wfo_rpt_compliance_VERIFY.sql. Snapshot (before): 80_wfo_rpt_compliance_SNAPSHOT.sql.
begin;

do $preflight$
declare v_t text; v_c text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112292000') then raise exception 'RPT_CMP_DRIFT: ledger row 20261112292000 already exists; this file is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') then raise exception 'RPT_CMP_DRIFT: file 73 (ledger 20261112285000) is not applied; apply it first. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_begin(text)') is null or to_regprocedure('wfo.fn_rpt_people(bigint,text,uuid,jsonb)') is null or to_regprocedure('wfo.fn_rpt_period(jsonb)') is null
     or to_regprocedure('wfo.fn_rpt_group(jsonb,integer)') is null or to_regprocedure('wfo.fn_rpt_current_statuses()') is null then
    raise exception 'RPT_CMP_DRIFT: a foundation helper from file 73 is missing (fn_rpt_begin, fn_rpt_people, fn_rpt_period, fn_rpt_group, fn_rpt_current_statuses). Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_compliance(jsonb)') is not null or to_regprocedure('wfo.fn_rpt_compliance_core(bigint,text,uuid,jsonb)') is not null then
    raise exception 'RPT_CMP_DRIFT: one of the functions already exists. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_leave_balance_rows(bigint,integer,uuid,uuid,uuid)') is null then raise exception 'RPT_CMP_DRIFT: wfo.fn_leave_balance_rows(bigint,integer,uuid,uuid,uuid) is missing. Nothing was changed.'; end if;
  foreach v_t in array array['wfo.wfo_employee', 'wfo.wfo_employee_document', 'wfo.wfo_document_type', 'wfo.wfo_employee_certification', 'wfo.wfo_employee_process', 'wfo.wfo_lifecycle_task', 'wfo.wfo_task',
                             'wfo.wfo_leave_type', 'wfo.wfo_holiday_calendar', 'mfin.legal_entity', 'mfin.project', 'admin.organization_location'] loop
    if to_regclass(v_t) is null then raise exception 'RPT_CMP_DRIFT: table % is missing. Nothing was changed.', v_t; end if;
  end loop;
  foreach v_c in array array['wfo.wfo_employee_document.review_status', 'wfo.wfo_employee_document.expires_on', 'wfo.wfo_employee_document.document_type_id', 'wfo.wfo_employee_document.status',
                             'wfo.wfo_document_type.display_name', 'wfo.wfo_employee_certification.expiry_date', 'wfo.wfo_employee_certification.certification_name', 'wfo.wfo_employee_certification.status',
                             'wfo.wfo_employee_process.journey_type', 'wfo.wfo_employee_process.process_status', 'wfo.wfo_employee_process.employee_id', 'wfo.wfo_lifecycle_task.wfo_task_id',
                             'wfo.wfo_lifecycle_task.employee_process_id', 'wfo.wfo_task.status', 'wfo.wfo_task.due_date', 'wfo.wfo_task.title', 'wfo.wfo_leave_type.is_active', 'wfo.wfo_holiday_calendar.is_active',
                             'mfin.legal_entity.status', 'mfin.project.lifecycle_status_code', 'admin.organization_location.status'] loop
    if not exists (select 1 from information_schema.columns where table_schema = split_part(v_c, '.', 1) and table_name = split_part(v_c, '.', 2) and column_name = split_part(v_c, '.', 3)) then
      raise exception 'RPT_CMP_DRIFT: column % is missing. Nothing was changed.', v_c; end if;
  end loop;
end $preflight$;

create function wfo.fn_rpt_compliance_core(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'mfin', 'admin', 'pg_temp' as $f$
declare
  v_from date; v_to date; v_today date := current_date; v_year integer := extract(year from current_date)::integer;
  v_await integer; v_rej integer; v_exp30 integer; v_acc integer; v_expd integer; v_docs_all integer;
  v_c60 integer; v_cexp integer; v_cnoexp integer; v_call integer; v_overdue integer; v_nopolicy integer;
  v_docs jsonb; v_certs jsonb; v_tasks jsonb; v_rows jsonb; v_trunc boolean;
begin
  select d.d_from, d.d_to into v_from, v_to from wfo.fn_rpt_period(p_filters) d;

  -- Documents (the evidence documents behind the WFO_HR_DOC_COMPLIANCE card; SUPERSEDED versions are history, not state).
  select count(*) filter (where d.review_status in ('SUBMITTED', 'UNDER_REVIEW')), count(*) filter (where d.review_status = 'REJECTED'),
         count(*) filter (where d.review_status = 'ACCEPTED' and d.expires_on between v_today and v_today + 30), count(*) filter (where d.review_status = 'ACCEPTED'),
         count(*) filter (where d.review_status = 'EXPIRED'), count(*)
    into v_await, v_rej, v_exp30, v_acc, v_expd, v_docs_all
    from wfo.wfo_employee_document d join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p on p.employee_id = d.employee_id
   where d.organization_id = p_org and d.status and d.review_status is not null and d.review_status <> 'SUPERSEDED';
  v_docs := jsonb_build_array(jsonb_build_object('label', 'Awaiting review', 'key', 'awaiting_review', 'value', v_await), jsonb_build_object('label', 'Accepted', 'key', 'accepted', 'value', v_acc),
                              jsonb_build_object('label', 'Rejected', 'key', 'rejected', 'value', v_rej), jsonb_build_object('label', 'Expired', 'key', 'expired', 'value', v_expd));

  -- Certifications.
  select count(*) filter (where c.expiry_date between v_today and v_today + 60), count(*) filter (where c.expiry_date < v_today), count(*) filter (where c.expiry_date is null), count(*)
    into v_c60, v_cexp, v_cnoexp, v_call
    from wfo.wfo_employee_certification c join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p on p.employee_id = c.employee_id where c.organization_id = p_org and c.status;
  select jsonb_build_array(jsonb_build_object('label', 'Already expired', 'key', 'expired', 'value', v_cexp)) || coalesce(jsonb_agg(jsonb_build_object('label', to_char(m.mth, 'YYYY-MM'), 'key', m.mth::text,
           'value', (select count(*) from wfo.wfo_employee_certification c join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p on p.employee_id = c.employee_id
                      where c.organization_id = p_org and c.status and c.expiry_date >= v_today and date_trunc('month', c.expiry_date) = m.mth)) order by m.mth), '[]'::jsonb)
    into v_certs from (select (date_trunc('month', v_today) + make_interval(months => g))::date as mth from generate_series(0, 11) g) m;

  -- Tasks of onboarding and offboarding processes still in flight.
  select jsonb_agg(jsonb_build_object('label', s.label, 'key', s.k, 'value', coalesce(t.n, 0)) order by s.ord), coalesce(sum(t.od), 0)::integer into v_tasks, v_overdue
    from (values (1, 'open', 'Open'), (2, 'in_progress', 'In progress'), (3, 'blocked', 'Blocked'), (4, 'done', 'Done'), (5, 'cancelled', 'Cancelled')) s (ord, k, label)
    left join (select tk.status, count(*) as n, count(*) filter (where tk.status in ('open', 'in_progress', 'blocked') and tk.due_date < v_today) as od
                 from wfo.wfo_task tk join wfo.wfo_lifecycle_task lt on lt.wfo_task_id = tk.task_id and lt.organization_id = p_org
                 join wfo.wfo_employee_process ep on ep.employee_process_id = lt.employee_process_id and ep.organization_id = p_org and ep.process_status in ('NOT_STARTED', 'ACTIVE', 'PAUSED')
                 join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p on p.employee_id = ep.employee_id
                where tk.organization_id = p_org group by tk.status) t on t.status = s.k;

  -- Working employees with no leave policy in force this year (same test as fn_hr_home_summary).
  select count(*) into v_nopolicy from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p join wfo.wfo_employee e on e.employee_id = p.employee_id and e.organization_id = p_org
   where e.employment_status = any (wfo.fn_rpt_current_statuses()) and not exists (select 1 from wfo.fn_leave_balance_rows(p_org, v_year, e.employee_id) b where b.has_policy);

  -- Worklist, most urgent first (dated items by date, then undated), capped at 200.
  with items as (
    select btrim(e.first_name || ' ' || e.last_name) as employee, 'Document' as kind, coalesce(dt.display_name, 'Document') as item, d.expires_on as due,
           case when d.review_status in ('SUBMITTED', 'UNDER_REVIEW') then 'Awaiting review' when d.review_status = 'REJECTED' then 'Rejected' else 'Expiring in 30 days' end as status
      from wfo.wfo_employee_document d join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p on p.employee_id = d.employee_id
      join wfo.wfo_employee e on e.employee_id = d.employee_id and e.organization_id = p_org left join wfo.wfo_document_type dt on dt.document_type_id = d.document_type_id
     where d.organization_id = p_org and d.status and d.review_status in ('SUBMITTED', 'UNDER_REVIEW', 'REJECTED', 'ACCEPTED')
       and (d.review_status <> 'ACCEPTED' or d.expires_on between v_today and v_today + 30)
    union all
    select btrim(e.first_name || ' ' || e.last_name), 'Certification', c.certification_name, c.expiry_date, case when c.expiry_date < v_today then 'Expired' else 'Expiring in 60 days' end
      from wfo.wfo_employee_certification c join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p on p.employee_id = c.employee_id
      join wfo.wfo_employee e on e.employee_id = c.employee_id and e.organization_id = p_org
     where c.organization_id = p_org and c.status and c.expiry_date <= v_today + 60
    union all
    select btrim(e.first_name || ' ' || e.last_name), initcap(lower(ep.journey_type)) || ' task', tk.title, tk.due_date, 'Overdue'
      from wfo.wfo_task tk join wfo.wfo_lifecycle_task lt on lt.wfo_task_id = tk.task_id and lt.organization_id = p_org
      join wfo.wfo_employee_process ep on ep.employee_process_id = lt.employee_process_id and ep.organization_id = p_org and ep.process_status in ('NOT_STARTED', 'ACTIVE', 'PAUSED')
      join wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p on p.employee_id = ep.employee_id join wfo.wfo_employee e on e.employee_id = ep.employee_id and e.organization_id = p_org
     where tk.organization_id = p_org and tk.status in ('open', 'in_progress', 'blocked') and tk.due_date < v_today
    union all
    select btrim(e.first_name || ' ' || e.last_name), 'Leave', 'No leave policy in force', null::date, 'Missing'
      from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p join wfo.wfo_employee e on e.employee_id = p.employee_id and e.organization_id = p_org
     where e.employment_status = any (wfo.fn_rpt_current_statuses()) and not exists (select 1 from wfo.fn_leave_balance_rows(p_org, v_year, e.employee_id) b where b.has_policy)
    union all
    -- The setup checklist of fn_org_admin_home_summary (file 70): an incomplete step is an item; ORG scope only.
    select 'Organization', 'Setup', s.item, null::date, 'Incomplete'
      from (values ('Legal entity', exists (select 1 from mfin.legal_entity le where le.organization_id = p_org and upper(le.status) = 'ACTIVE')),
                   ('Leave type', exists (select 1 from wfo.wfo_leave_type t where t.organization_id = p_org and t.is_active)),
                   ('Holiday calendar', exists (select 1 from wfo.wfo_holiday_calendar c where c.organization_id = p_org and c.is_active)),
                   ('Work location', exists (select 1 from admin.organization_location l where l.organization_id = p_org and upper(l.status) = 'ACTIVE')),
                   ('Project', exists (select 1 from mfin.project pr where pr.organization_id = p_org and pr.lifecycle_status_code <> 'CANCELLED'))) s (item, complete)
     where p_scope = 'ORG' and not s.complete),
  numbered as (select i.*, row_number() over (order by i.due nulls last, i.kind, i.employee) as rn from items i)
  select coalesce(jsonb_agg(jsonb_build_object('employee', n.employee, 'kind', n.kind, 'item', n.item, 'due', n.due, 'status', n.status) order by n.rn) filter (where n.rn <= 200), '[]'::jsonb), coalesce(max(n.rn), 0) > 200
    into v_rows, v_trunc from numbered n;

  return jsonb_build_object('code', 'COMPLIANCE', 'scope', p_scope, 'period', jsonb_build_object('from', v_from, 'to', v_to),
    'kpis', jsonb_build_array(
      jsonb_build_object('key', 'documents_awaiting_review', 'label', 'Documents awaiting review', 'value', v_await, 'unit', 'count', 'hint', 'Submitted or under review, as at today.', 'drill', 'COMPLIANCE'),
      jsonb_build_object('key', 'documents_rejected', 'label', 'Documents rejected', 'value', v_rej, 'unit', 'count', 'hint', 'Rejected and not yet replaced.', 'drill', 'COMPLIANCE'),
      jsonb_build_object('key', 'documents_expiring_30d', 'label', 'Documents expiring in 30 days', 'value', v_exp30, 'unit', 'count', 'hint', 'Accepted documents whose expiry falls in the next 30 days.', 'drill', 'COMPLIANCE'),
      jsonb_build_object('key', 'certifications_expiring_60d', 'label', 'Certifications expiring in 60 days', 'value', v_c60, 'unit', 'count', 'drill', 'COMPLIANCE'),
      jsonb_build_object('key', 'certifications_expired', 'label', 'Certifications expired', 'value', v_cexp, 'unit', 'count', 'drill', 'COMPLIANCE'),
      jsonb_build_object('key', 'tasks_overdue', 'label', 'Onboarding and offboarding tasks overdue', 'value', v_overdue, 'unit', 'count', 'hint', 'Open, in progress or blocked, past the due date.', 'drill', 'COMPLIANCE'),
      jsonb_build_object('key', 'employees_without_leave_policy', 'label', 'Employees without a leave policy', 'value', v_nopolicy, 'unit', 'count', 'hint', 'Working employees with no policy in force this year.', 'drill', 'COMPLIANCE')),
    'charts', jsonb_build_array(
      jsonb_build_object('id', 'documents_by_status', 'title', 'Documents by status', 'kind', 'donut', 'unit', 'count', 'series', jsonb_build_array(jsonb_build_object('name', 'Documents', 'points', v_docs)),
        'note', 'Superseded versions are not counted.'),
      jsonb_build_object('id', 'certification_expiry', 'title', 'Certifications by expiry month', 'kind', 'columns', 'unit', 'count', 'series', jsonb_build_array(jsonb_build_object('name', 'Certifications', 'points', v_certs)),
        'missing', jsonb_build_object('count', v_cnoexp, 'of', v_call, 'field', 'expiry date'), 'note', 'The next 12 months, plus those already expired.'),
      jsonb_build_object('id', 'tasks_by_status', 'title', 'Onboarding and offboarding tasks by status', 'kind', 'donut', 'unit', 'count', 'series', jsonb_build_array(jsonb_build_object('name', 'Tasks', 'points', coalesce(v_tasks, '[]'::jsonb))),
        'note', 'Processes that are not started, active or paused.')),
    'table', jsonb_build_object('columns', jsonb_build_array(jsonb_build_object('key', 'employee', 'label', 'Employee', 'type', 'text'), jsonb_build_object('key', 'kind', 'label', 'Kind', 'type', 'text'),
        jsonb_build_object('key', 'item', 'label', 'Item', 'type', 'text'), jsonb_build_object('key', 'due', 'label', 'Due or expiry', 'type', 'date'), jsonb_build_object('key', 'status', 'label', 'Status', 'type', 'text')),
        'rows', v_rows, 'truncated', coalesce(v_trunc, false)),
    'unavailable', jsonb_build_array(jsonb_build_object('label', 'Training completion', 'reason', 'No training or course records exist yet.'),
                                     jsonb_build_object('label', 'Safety incidents', 'reason', 'No safety or incident data is captured.')));
end
$f$;

create function wfo.fn_rpt_compliance(p_filters jsonb default '{}'::jsonb)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'mfin', 'admin', 'pg_temp' as $f$
declare v_org bigint; v_scope text; v_caller uuid;
begin
  -- fn_rpt_begin raises 28000 (no session), 42501 (must change password, or no READ on WFO_RPT_COMPLIANCE) and takes the organization from admin.fn_caller_organization_id().
  select b.org, b.scope, b.caller_employee_id into v_org, v_scope, v_caller from wfo.fn_rpt_begin('COMPLIANCE') b;
  return wfo.fn_rpt_compliance_core(v_org, v_scope, v_caller, coalesce(p_filters, '{}'::jsonb));
end
$f$;

revoke all on function wfo.fn_rpt_compliance(jsonb), wfo.fn_rpt_compliance_core(bigint, text, uuid, jsonb) from public, anon, authenticated;
grant execute on function wfo.fn_rpt_compliance(jsonb) to authenticated, service_role;
grant execute on function wfo.fn_rpt_compliance_core(bigint, text, uuid, jsonb) to service_role;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_rpt_compliance(jsonb)', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_rpt_compliance(jsonb)', 'execute')
     or has_function_privilege('anon', 'wfo.fn_rpt_compliance_core(bigint,text,uuid,jsonb)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_rpt_compliance_core(bigint,text,uuid,jsonb)', 'execute') then
    raise exception 'RPT_CMP_POSTCHECK: the functions do not have the intended ACL. Rolling back.';
  end if;
  if exists (select 1 from pg_proc where oid in ('wfo.fn_rpt_compliance(jsonb)'::regprocedure, 'wfo.fn_rpt_compliance_core(bigint,text,uuid,jsonb)'::regprocedure) and not prosecdef) then
    raise exception 'RPT_CMP_POSTCHECK: a function is not SECURITY DEFINER. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112292000', 'wfo_rpt_compliance');
commit;
