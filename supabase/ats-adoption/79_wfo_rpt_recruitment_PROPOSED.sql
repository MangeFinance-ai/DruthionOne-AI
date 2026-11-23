-- PROPOSED -- NOT APPLIED. Reports round (file 79): the Recruitment report, wfo.fn_rpt_recruitment and its core.
-- Records itself in supabase_migrations.schema_migrations as 20261112291000 (name wfo_rpt_recruitment). Needs file 73 (ledger 20261112285000, the report foundation) applied first.
-- Contract: src/features/wfo/contracts/reports.contracts.ts (Report). Spec: docs/WFO-REPORTS.md sections 2 to 4.
--
-- WHAT IT ADDS (four functions, no table, no data change)
--   wfo.fn_rpt_recruitment(p_filters jsonb default '{}')   PUBLIC. Calls wfo.fn_rpt_begin('RECRUITMENT') (28000 without a session, 42501 on must-change-password or without READ on WFO_RPT_RECRUITMENT), then the core.
--   wfo.fn_rpt_recruitment_core(p_org, p_scope, p_caller, p_filters)   INTERNAL. Builds the Report JSON, checks no privilege (the dashboard, file 81, calls it after its own check). Revoked from users.
--   wfo.fn_rpt_rec_openings / fn_rpt_rec_apps   INTERNAL helpers (revoked from users): the openings and the applications the filters admit, so every KPI, chart and table row reads the same rows.
--
-- LIVE FACTS THE DESIGN HAD TO ADAPT TO (checked read-only on 12 Nov 2026; the repo SQL is not authoritative)
--   * The ATS tables (wfo_ats_opening, _application, _candidate, _offer, _stage_history) are organization scoped and hold NO rows yet, so every number is 0 or null today; the shapes were checked from the columns and the check
--     constraints, and the status words from the app (OPENING_STATUSES DRAFT, PENDING_APPROVAL, OPEN, ON_HOLD, CLOSED, CANCELLED; applications ACTIVE, HIRED, REJECTED, WITHDRAWN; stages NEW, SCREENING, INTERVIEW, OFFER, HIRED;
--     offers DRAFT, PENDING_APPROVAL, APPROVED, SENT, ACCEPTED, DECLINED, WITHDRAWN, REJECTED). Statuses and stages are compared upper-cased.
--   * There is NO "offer accepted at" or "offer sent at" column. The offer lifecycle (file 20261103220000) makes an offer's terms and approval fields immutable outside DRAFT, so the updated_at of an ACCEPTED offer is the moment
--     of acceptance; that is the date used for time to fill and time to hire. "Offers sent or decided" = status SENT, ACCEPTED or DECLINED.
--   * There is no hired-at column on an application either; hires are applications with status HIRED, dated by their application date (the period filter applies to application dates, as the design says).
--   * Cost per hire: no recruiting cost is captured anywhere (agency fees, advertising), so the tile carries `unavailable`.
--   * Filters: department_id applies through the opening's department. legal_entity_id applies through the opening's department too: an opening matches when its department has at least one employee of that legal entity (a
--     department row has no entity of its own). work_location_id is NOT applied: an opening's location is free text (wfo_ats_opening.location), not a location id; the table notes this. TEAM scope (never granted by default)
--     is limited to openings where the caller is hiring manager or recruiter.
--
-- WHAT IT COUNTS (one definition each)
--   open_positions = sum of `positions` over openings with status OPEN (a missing count is 1). applicants = applications received in the period. hires = applications with status HIRED received in the period.
--   hiring_conversion = hires / applications x 100. offer_acceptance = accepted offers / offers SENT, ACCEPTED or DECLINED x 100. time_to_hire (days) = application date to offer acceptance, averaged over accepted applications.
--   time_to_fill (days) = opening approval date to the FIRST acceptance on that opening, averaged over openings with an approval date. `previous` is the same measure for the previous period of equal length.
--   Charts: funnel (applications that REACHED each stage: the highest of current_stage and every stage_history.to_stage), source_effectiveness (hires / applications per source, trimmed and lower-cased; applications with no source
--   are in `missing`), applicants_per_opening (top 10), skills_in_demand (required_skills of OPEN openings, split on , ; / |, trimmed, lower-cased, counted once per opening, top 10).
--   Table: the openings in the selection (open or on hold, created in the period, or with applications in it) with applicant count, hires, status and days open (approval date, else creation date, to today for OPEN or to the last update); capped at 200 rows (`truncated`).
--
-- Applications and candidates are not employees, so the under-5 rule for people groups does not apply to the funnel; no individual candidate, name, email or salary is returned anywhere (offers' salary columns are never read).
-- Organization comes from the caller (fn_rpt_begin), never a parameter; every query filters organization_id.
-- ACL: public function authenticated yes, anon no; core and helpers authenticated no, anon no (service_role keeps execute). SECURITY DEFINER, pinned search_path.
-- Rollback: rollbacks/79_wfo_rpt_recruitment_PROPOSED_rollback.sql. Verify: 79_wfo_rpt_recruitment_VERIFY.sql. Snapshot (before): 79_wfo_rpt_recruitment_SNAPSHOT.sql.
begin;

do $preflight$
declare v_t text; v_c text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112291000') then raise exception 'RPT_REC_DRIFT: ledger row 20261112291000 already exists; this file is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') then raise exception 'RPT_REC_DRIFT: file 73 (ledger 20261112285000) is not applied; apply it first. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_begin(text)') is null or to_regprocedure('wfo.fn_rpt_people(bigint,text,uuid,jsonb)') is null or to_regprocedure('wfo.fn_rpt_period(jsonb)') is null
     or to_regprocedure('wfo.fn_rpt_group(jsonb,integer)') is null or to_regprocedure('wfo.fn_rpt_current_statuses()') is null then
    raise exception 'RPT_REC_DRIFT: a foundation helper from file 73 is missing (fn_rpt_begin, fn_rpt_people, fn_rpt_period, fn_rpt_group, fn_rpt_current_statuses). Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_recruitment(jsonb)') is not null or to_regprocedure('wfo.fn_rpt_recruitment_core(bigint,text,uuid,jsonb)') is not null
     or to_regprocedure('wfo.fn_rpt_rec_openings(bigint,text,uuid,jsonb)') is not null or to_regprocedure('wfo.fn_rpt_rec_apps(bigint,text,uuid,jsonb,date,date)') is not null then
    raise exception 'RPT_REC_DRIFT: one of the functions already exists. Nothing was changed.'; end if;
  foreach v_t in array array['wfo.wfo_ats_opening', 'wfo.wfo_ats_application', 'wfo.wfo_ats_offer', 'wfo.wfo_ats_stage_history', 'wfo.wfo_department', 'wfo.wfo_employee'] loop
    if to_regclass(v_t) is null then raise exception 'RPT_REC_DRIFT: table % is missing. Nothing was changed.', v_t; end if;
  end loop;
  foreach v_c in array array['wfo_ats_opening.opening_id', 'wfo_ats_opening.requisition_code', 'wfo_ats_opening.title', 'wfo_ats_opening.department_id', 'wfo_ats_opening.status', 'wfo_ats_opening.positions',
                             'wfo_ats_opening.approved_at', 'wfo_ats_opening.created_at', 'wfo_ats_opening.updated_at', 'wfo_ats_opening.required_skills', 'wfo_ats_opening.hiring_manager_employee_id',
                             'wfo_ats_opening.recruiter_employee_id', 'wfo_ats_application.application_id', 'wfo_ats_application.opening_id', 'wfo_ats_application.current_stage', 'wfo_ats_application.status',
                             'wfo_ats_application.source', 'wfo_ats_application.applied_at', 'wfo_ats_offer.application_id', 'wfo_ats_offer.status', 'wfo_ats_offer.updated_at',
                             'wfo_ats_stage_history.application_id', 'wfo_ats_stage_history.to_stage', 'wfo_employee.legal_entity_uuid'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = split_part(v_c, '.', 1) and column_name = split_part(v_c, '.', 2)) then
      raise exception 'RPT_REC_DRIFT: column % is missing. Nothing was changed.', v_c; end if;
  end loop;
end $preflight$;

-- Helper 1 (internal): the openings the filters admit. Department filter on the opening's department; entity filter through a department employee; TEAM = the caller's openings.
create function wfo.fn_rpt_rec_openings(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb)
returns table (opening_id uuid, requisition_code text, title text, department_id uuid, status text, positions integer, approved_at timestamptz, created_at timestamptz, updated_at timestamptz, required_skills text[])
language sql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  select o.opening_id, o.requisition_code, o.title, o.department_id, upper(o.status), o.positions, o.approved_at, o.created_at, o.updated_at, o.required_skills
    from wfo.wfo_ats_opening o
   where o.organization_id = p_org
     and (nullif(p_filters ->> 'department_id', '') is null or o.department_id = (p_filters ->> 'department_id')::uuid)
     and (nullif(p_filters ->> 'legal_entity_id', '') is null or exists (select 1 from wfo.wfo_employee e where e.organization_id = p_org and e.department_id = o.department_id and e.legal_entity_uuid = (p_filters ->> 'legal_entity_id')::uuid))
     and (p_scope = 'ORG' or o.hiring_manager_employee_id = p_caller or o.recruiter_employee_id = p_caller)
$f$;

-- Helper 2 (internal): applications received in [p_from, p_to] on those openings, with the highest stage reached (1 NEW .. 5 HIRED), the acceptance date of an ACCEPTED offer and whether an offer was sent or decided.
create function wfo.fn_rpt_rec_apps(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb, p_from date, p_to date)
returns table (application_id uuid, opening_id uuid, status text, source text, applied_at timestamptz, stage_rank integer, accepted_at timestamptz, offer_decided boolean)
language sql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  select a.application_id, a.opening_id, upper(a.status), nullif(lower(btrim(a.source)), ''), a.applied_at,
         greatest(case upper(a.current_stage) when 'NEW' then 1 when 'SCREENING' then 2 when 'INTERVIEW' then 3 when 'OFFER' then 4 when 'HIRED' then 5 else 1 end,
                  coalesce((select max(case upper(h.to_stage) when 'NEW' then 1 when 'SCREENING' then 2 when 'INTERVIEW' then 3 when 'OFFER' then 4 when 'HIRED' then 5 else 1 end)
                              from wfo.wfo_ats_stage_history h where h.organization_id = p_org and h.application_id = a.application_id), 1)),
         (select min(f.updated_at) from wfo.wfo_ats_offer f where f.organization_id = p_org and f.application_id = a.application_id and upper(f.status) = 'ACCEPTED'),
         exists (select 1 from wfo.wfo_ats_offer f where f.organization_id = p_org and f.application_id = a.application_id and upper(f.status) in ('SENT', 'ACCEPTED', 'DECLINED'))
    from wfo.wfo_ats_application a
    join wfo.fn_rpt_rec_openings(p_org, p_scope, p_caller, p_filters) o on o.opening_id = a.opening_id
   where a.organization_id = p_org and a.applied_at::date >= p_from and a.applied_at::date <= p_to
$f$;

create function wfo.fn_rpt_recruitment_core(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare
  v_from date; v_to date; v_pfrom date; v_pto date;
  v_open integer; v_apps integer; v_hires integer; v_dec integer; v_acc integer; v_tth numeric; v_ttf numeric;
  v_papps integer; v_phires integer; v_pdec integer; v_pacc integer; v_ptth numeric; v_pttf numeric;
  v_funnel jsonb; v_src jsonb; v_per jsonb; v_skills jsonb; v_rows jsonb; v_nosrc integer; v_trunc boolean;
begin
  begin
    perform (p_filters ->> 'department_id')::uuid, (p_filters ->> 'legal_entity_id')::uuid;
  exception when invalid_text_representation then raise exception 'A filter value is malformed.' using errcode = '22023';
  end;
  select d.d_from, d.d_to, d.p_from, d.p_to into v_from, v_to, v_pfrom, v_pto from wfo.fn_rpt_period(p_filters) d;

  select coalesce(sum(coalesce(o.positions, 1)), 0) into v_open from wfo.fn_rpt_rec_openings(p_org, p_scope, p_caller, p_filters) o where o.status = 'OPEN';

  select count(*), count(*) filter (where a.status = 'HIRED'), count(*) filter (where a.offer_decided), count(*) filter (where a.accepted_at is not null),
         avg(extract(epoch from (a.accepted_at - a.applied_at)) / 86400) filter (where a.accepted_at is not null)
    into v_apps, v_hires, v_dec, v_acc, v_tth from wfo.fn_rpt_rec_apps(p_org, p_scope, p_caller, p_filters, v_from, v_to) a;
  select count(*), count(*) filter (where a.status = 'HIRED'), count(*) filter (where a.offer_decided), count(*) filter (where a.accepted_at is not null),
         avg(extract(epoch from (a.accepted_at - a.applied_at)) / 86400) filter (where a.accepted_at is not null)
    into v_papps, v_phires, v_pdec, v_pacc, v_ptth from wfo.fn_rpt_rec_apps(p_org, p_scope, p_caller, p_filters, v_pfrom, v_pto) a;
  -- Time to fill: per opening, approval date to its first acceptance; openings without an approval date are left out.
  select avg(x.d) into v_ttf from (select min(a.accepted_at)::date - o.approved_at::date as d from wfo.fn_rpt_rec_apps(p_org, p_scope, p_caller, p_filters, v_from, v_to) a
                                     join wfo.fn_rpt_rec_openings(p_org, p_scope, p_caller, p_filters) o on o.opening_id = a.opening_id
                                    where a.accepted_at is not null and o.approved_at is not null group by o.opening_id, o.approved_at) x;
  select avg(x.d) into v_pttf from (select min(a.accepted_at)::date - o.approved_at::date as d from wfo.fn_rpt_rec_apps(p_org, p_scope, p_caller, p_filters, v_pfrom, v_pto) a
                                      join wfo.fn_rpt_rec_openings(p_org, p_scope, p_caller, p_filters) o on o.opening_id = a.opening_id
                                     where a.accepted_at is not null and o.approved_at is not null group by o.opening_id, o.approved_at) x;

  -- Funnel: applications that reached each stage.
  select jsonb_agg(jsonb_build_object('label', s.label, 'key', s.label, 'value', (select count(*) from wfo.fn_rpt_rec_apps(p_org, p_scope, p_caller, p_filters, v_from, v_to) a where a.stage_rank >= s.rk)) order by s.rk)
    into v_funnel from (values (1, 'New'), (2, 'Screening'), (3, 'Interview'), (4, 'Offer'), (5, 'Hired')) s (rk, label);

  -- Source effectiveness: hiring rate per source (applications with no source are counted in `missing`).
  select count(*) filter (where a.source is null) into v_nosrc from wfo.fn_rpt_rec_apps(p_org, p_scope, p_caller, p_filters, v_from, v_to) a;
  select coalesce(jsonb_agg(jsonb_build_object('label', initcap(t.src), 'key', t.src, 'value', round(t.hires * 100.0 / t.n, 1), 'extra', t.n) order by t.hires * 1.0 / t.n desc, t.n desc, t.src), '[]'::jsonb) into v_src
    from (select a.source as src, count(*) as n, count(*) filter (where a.status = 'HIRED') as hires from wfo.fn_rpt_rec_apps(p_org, p_scope, p_caller, p_filters, v_from, v_to) a where a.source is not null group by a.source) t;

  -- Applicants per opening (top 10).
  select coalesce(jsonb_agg(jsonb_build_object('label', t.label, 'key', t.opening_id::text, 'value', t.n) order by t.n desc, t.label), '[]'::jsonb) into v_per
    from (select o.opening_id, coalesce(nullif(o.requisition_code || ' ', ' '), '') || o.title as label, count(*) as n
            from wfo.fn_rpt_rec_apps(p_org, p_scope, p_caller, p_filters, v_from, v_to) a join wfo.fn_rpt_rec_openings(p_org, p_scope, p_caller, p_filters) o on o.opening_id = a.opening_id
           group by o.opening_id, o.requisition_code, o.title order by count(*) desc, o.title limit 10) t;

  -- Skills requested by OPEN openings: free text split on , ; / | then trimmed and lower-cased; once per opening; top 10.
  select coalesce(jsonb_agg(jsonb_build_object('label', t.skill, 'key', t.skill, 'value', t.n) order by t.n desc, t.skill), '[]'::jsonb) into v_skills
    from (select s.skill, count(distinct s.opening_id) as n
            from (select o.opening_id, nullif(lower(btrim(part)), '') as skill
                    from wfo.fn_rpt_rec_openings(p_org, p_scope, p_caller, p_filters) o
                    cross join lateral unnest(coalesce(o.required_skills, '{}'::text[])) el
                    cross join lateral regexp_split_to_table(el, '[,;/|]') part where o.status = 'OPEN') s
           where s.skill is not null group by s.skill order by count(distinct s.opening_id) desc, s.skill limit 10) t;

  -- Table: the openings in the selection, capped at 200 rows.
  select coalesce(jsonb_agg(r.j order by r.ord), '[]'::jsonb) into v_rows
    from (select jsonb_build_object('requisition', o.requisition_code, 'title', o.title, 'department', d.department_name, 'status', o.status, 'applicants', coalesce(ap.n, 0), 'hires', coalesce(ap.h, 0),
                   'days_open', (case when o.status = 'OPEN' then current_date else o.updated_at::date end) - coalesce(o.approved_at, o.created_at)::date) as j,
                 row_number() over (order by (o.status = 'OPEN') desc, (o.status = 'ON_HOLD') desc, o.created_at desc) as ord
            from wfo.fn_rpt_rec_openings(p_org, p_scope, p_caller, p_filters) o
            left join wfo.wfo_department d on d.department_id = o.department_id and d.organization_id = p_org
            left join (select a.opening_id, count(*) as n, count(*) filter (where a.status = 'HIRED') as h from wfo.fn_rpt_rec_apps(p_org, p_scope, p_caller, p_filters, v_from, v_to) a group by a.opening_id) ap on ap.opening_id = o.opening_id
           where o.status in ('OPEN', 'ON_HOLD') or ap.n > 0 or o.created_at::date between v_from and v_to
           order by (o.status = 'OPEN') desc, (o.status = 'ON_HOLD') desc, o.created_at desc limit 201) r where r.ord <= 200;
  select (select count(*) from wfo.fn_rpt_rec_openings(p_org, p_scope, p_caller, p_filters) o left join (select distinct a.opening_id from wfo.fn_rpt_rec_apps(p_org, p_scope, p_caller, p_filters, v_from, v_to) a) ap on ap.opening_id = o.opening_id
           where o.status in ('OPEN', 'ON_HOLD') or ap.opening_id is not null or o.created_at::date between v_from and v_to) > 200 into v_trunc;

  return jsonb_build_object('code', 'RECRUITMENT', 'scope', p_scope, 'period', jsonb_build_object('from', v_from, 'to', v_to),
    'kpis', jsonb_build_array(
      jsonb_build_object('key', 'open_positions', 'label', 'Open positions', 'value', v_open, 'unit', 'count', 'hint', 'Positions on openings with status OPEN, today.', 'drill', 'RECRUITMENT'),
      jsonb_build_object('key', 'applicants', 'label', 'Applicants', 'value', v_apps, 'unit', 'count', 'previous', v_papps, 'hint', 'Applications received in the period.', 'drill', 'RECRUITMENT'),
      jsonb_build_object('key', 'hires', 'label', 'Hires', 'value', v_hires, 'unit', 'count', 'previous', v_phires, 'hint', 'Applications received in the period that reached HIRED.', 'drill', 'RECRUITMENT'),
      jsonb_build_object('key', 'hiring_conversion', 'label', 'Hiring conversion', 'value', case when v_apps > 0 then round(v_hires * 100.0 / v_apps, 1) end, 'unit', 'percent',
        'previous', case when v_papps > 0 then round(v_phires * 100.0 / v_papps, 1) end, 'hint', case when v_apps = 0 then 'No applications in this period.' else 'Hires / applications received.' end, 'drill', 'RECRUITMENT'),
      jsonb_build_object('key', 'offer_acceptance', 'label', 'Offer acceptance', 'value', case when v_dec > 0 then round(v_acc * 100.0 / v_dec, 1) end, 'unit', 'percent',
        'previous', case when v_pdec > 0 then round(v_pacc * 100.0 / v_pdec, 1) end, 'hint', case when v_dec = 0 then 'No offers sent or decided.' else 'Accepted / offers sent or decided.' end, 'drill', 'RECRUITMENT'),
      jsonb_build_object('key', 'time_to_fill', 'label', 'Average time to fill', 'value', round(v_ttf, 1), 'unit', 'days', 'previous', round(v_pttf, 1),
        'hint', 'Opening approval to first accepted offer; dash when none yet.', 'drill', 'RECRUITMENT'),
      jsonb_build_object('key', 'time_to_hire', 'label', 'Average time to hire', 'value', round(v_tth, 1), 'unit', 'days', 'previous', round(v_ptth, 1),
        'hint', 'Application date to accepted offer; dash when none yet.', 'drill', 'RECRUITMENT'),
      jsonb_build_object('key', 'cost_per_hire', 'label', 'Cost per hire', 'value', null, 'unit', 'money', 'unavailable', 'No recruiting cost (agency fees, advertising) is captured.')),
    'charts', jsonb_build_array(
      jsonb_build_object('id', 'funnel', 'title', 'Hiring funnel', 'kind', 'funnel', 'unit', 'count', 'series', jsonb_build_array(jsonb_build_object('name', 'Applications that reached the stage', 'points', coalesce(v_funnel, '[]'::jsonb))),
        'note', 'Counts applications received in the period by the furthest stage they reached.'),
      jsonb_build_object('id', 'source_effectiveness', 'title', 'Source effectiveness', 'kind', 'bars', 'unit', 'percent', 'series', jsonb_build_array(jsonb_build_object('name', 'Hiring rate', 'points', v_src)),
        'missing', jsonb_build_object('count', v_nosrc, 'of', v_apps, 'field', 'source'), 'note', 'Hires / applications per source; the number behind each bar is the application count.'),
      jsonb_build_object('id', 'applicants_per_opening', 'title', 'Applicants per opening', 'kind', 'bars', 'unit', 'count', 'series', jsonb_build_array(jsonb_build_object('name', 'Applicants', 'points', v_per)), 'note', 'Top 10 openings.'),
      jsonb_build_object('id', 'skills_in_demand', 'title', 'Skills requested by open positions', 'kind', 'bars', 'unit', 'count', 'series', jsonb_build_array(jsonb_build_object('name', 'Open positions asking for the skill', 'points', v_skills)),
        'note', 'From the free-text required skills of OPEN openings; top 10.')),
    'table', jsonb_build_object('columns', jsonb_build_array(jsonb_build_object('key', 'requisition', 'label', 'Requisition', 'type', 'text'), jsonb_build_object('key', 'title', 'label', 'Opening', 'type', 'text'),
        jsonb_build_object('key', 'department', 'label', 'Department', 'type', 'text'), jsonb_build_object('key', 'status', 'label', 'Status', 'type', 'text'),
        jsonb_build_object('key', 'applicants', 'label', 'Applicants', 'type', 'number'), jsonb_build_object('key', 'hires', 'label', 'Hires', 'type', 'number'), jsonb_build_object('key', 'days_open', 'label', 'Days open', 'type', 'number')),
        'rows', v_rows, 'truncated', coalesce(v_trunc, false)),
    'unavailable', jsonb_build_array(jsonb_build_object('label', 'Cost per hire', 'reason', 'No recruiting cost (agency fees, advertising) is captured.'),
                                     jsonb_build_object('label', 'Work location filter', 'reason', 'An opening''s location is free text, so the location filter is not applied to this report.')));
end
$f$;

create function wfo.fn_rpt_recruitment(p_filters jsonb default '{}'::jsonb)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_org bigint; v_scope text; v_caller uuid;
begin
  -- fn_rpt_begin raises 28000 (no session), 42501 (must change password, or no READ on WFO_RPT_RECRUITMENT) and takes the organization from admin.fn_caller_organization_id().
  select b.org, b.scope, b.caller_employee_id into v_org, v_scope, v_caller from wfo.fn_rpt_begin('RECRUITMENT') b;
  return wfo.fn_rpt_recruitment_core(v_org, v_scope, v_caller, coalesce(p_filters, '{}'::jsonb));
end
$f$;

revoke all on function wfo.fn_rpt_recruitment(jsonb), wfo.fn_rpt_recruitment_core(bigint, text, uuid, jsonb), wfo.fn_rpt_rec_openings(bigint, text, uuid, jsonb),
  wfo.fn_rpt_rec_apps(bigint, text, uuid, jsonb, date, date) from public, anon, authenticated;
grant execute on function wfo.fn_rpt_recruitment(jsonb) to authenticated, service_role;
grant execute on function wfo.fn_rpt_recruitment_core(bigint, text, uuid, jsonb), wfo.fn_rpt_rec_openings(bigint, text, uuid, jsonb), wfo.fn_rpt_rec_apps(bigint, text, uuid, jsonb, date, date) to service_role;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_rpt_recruitment(jsonb)', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_rpt_recruitment(jsonb)', 'execute')
     or has_function_privilege('anon', 'wfo.fn_rpt_recruitment_core(bigint,text,uuid,jsonb)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_rpt_recruitment_core(bigint,text,uuid,jsonb)', 'execute')
     or has_function_privilege('authenticated', 'wfo.fn_rpt_rec_openings(bigint,text,uuid,jsonb)', 'execute') or has_function_privilege('anon', 'wfo.fn_rpt_rec_openings(bigint,text,uuid,jsonb)', 'execute')
     or has_function_privilege('authenticated', 'wfo.fn_rpt_rec_apps(bigint,text,uuid,jsonb,date,date)', 'execute') or has_function_privilege('anon', 'wfo.fn_rpt_rec_apps(bigint,text,uuid,jsonb,date,date)', 'execute') then
    raise exception 'RPT_REC_POSTCHECK: the functions do not have the intended ACL. Rolling back.';
  end if;
  if exists (select 1 from pg_proc where oid in ('wfo.fn_rpt_recruitment(jsonb)'::regprocedure, 'wfo.fn_rpt_recruitment_core(bigint,text,uuid,jsonb)'::regprocedure) and not prosecdef) then
    raise exception 'RPT_REC_POSTCHECK: a function is not SECURITY DEFINER. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112291000', 'wfo_rpt_recruitment');
commit;
