-- PROPOSED -- NOT APPLIED. Reports round (file 78): the Diversity and demographics report, wfo.fn_rpt_diversity and its core.
-- Records itself in supabase_migrations.schema_migrations as 20261112290000 (name wfo_rpt_diversity). Needs file 73 (ledger 20261112285000, the report foundation) applied first.
-- Contract: src/features/wfo/contracts/reports.contracts.ts (Report). Spec: docs/WFO-REPORTS.md sections 2 to 4.
--
-- WHAT IT ADDS (four functions, no table, no data change)
--   wfo.fn_rpt_diversity(p_filters jsonb default '{}')   PUBLIC. Calls wfo.fn_rpt_begin('DIVERSITY') (28000 without a session, 42501 on must-change-password or without READ on WFO_RPT_DIVERSITY), then the core.
--   wfo.fn_rpt_diversity_core(p_org, p_scope, p_caller, p_filters)   INTERNAL. Builds the Report JSON, checks no privilege (the dashboard, file 81, calls it after its own check). Revoked from users.
--   wfo.fn_rpt_div_rows / fn_rpt_div_chart   INTERNAL helpers (revoked from users): one row of demographic facts per working person, and the chart builder that applies the under-5 rule.
--
-- WHAT IT COUNTS
--   People = employees in scope (wfo.fn_rpt_people: organization, scope, entity/department/location filters) who are WORKING now (status in wfo.fn_rpt_current_statuses()) with a hire date on or before the period end
--   (a missing hire date counts as before). Demographics come from wfo.wfo_employee_personal (gender, date_of_birth, nationality; status = true) and wfo.wfo_employee.work_location_id.
--   Charts: gender (donut), age_group (bars: under 25, 25-34, 35-44, 45-54, 55 and over, age on the period end or today if earlier), nationality (bars), location (bars; a click filters by work_location_id).
--   Gender is whatever is stored, lower-cased and trimmed ('undisclosed' is a group of its own, never "missing"); nationality is trimmed and case-folded so "indian" and "Indian" are one group.
--   A blank or absent value is MISSING and is counted in `missing {count, of, field}` on every chart (of = all working people); missing people are never placed in a group.
--   KPIs: total_people (previous = people working on the previous period's end: hired by then and not left before it), missing_gender, missing_dob, missing_nationality.
--   Table: one row per group of every chart (dimension, group, count, percent). Percent is the share of the people PLACED on that dimension (those with the field), not of everybody.
--
-- PRIVACY
--   * No employee-level row, and no individual date of birth or gender, is returned anywhere. The helper that holds per-person facts is internal and revoked from every user role.
--   * Every group goes through wfo.fn_rpt_group (min 5): groups under 5 people are merged into one "Other", which is itself hidden if under 5; `suppressed` says how many people were affected.
--     The missing counts are the people NOT placed, so they are shown as counts only; if you worry that a missing count under 5 identifies someone, raise the threshold in file 73, not here.
--   * Organization comes from the caller (fn_rpt_begin), never a parameter; every query filters organization_id and joins wfo.fn_rpt_people.
-- LIVE CHECK (12 Nov 2026): wfo_employee_personal has gender (male, female, undisclosed, null), date_of_birth, nationality as free text; no check constraint on gender, so the values above are what exists today.
-- ACL: public function authenticated yes, anon no; core and helpers authenticated no, anon no (service_role keeps execute). SECURITY DEFINER, pinned search_path.
-- Rollback: rollbacks/78_wfo_rpt_diversity_PROPOSED_rollback.sql. Verify: 78_wfo_rpt_diversity_VERIFY.sql. Snapshot (before): 78_wfo_rpt_diversity_SNAPSHOT.sql.
begin;

do $preflight$
declare v_t text; v_c text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112290000') then raise exception 'RPT_DIV_DRIFT: ledger row 20261112290000 already exists; this file is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') then raise exception 'RPT_DIV_DRIFT: file 73 (ledger 20261112285000) is not applied; apply it first. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_begin(text)') is null or to_regprocedure('wfo.fn_rpt_people(bigint,text,uuid,jsonb)') is null or to_regprocedure('wfo.fn_rpt_period(jsonb)') is null
     or to_regprocedure('wfo.fn_rpt_group(jsonb,integer)') is null or to_regprocedure('wfo.fn_rpt_current_statuses()') is null then
    raise exception 'RPT_DIV_DRIFT: a foundation helper from file 73 is missing (fn_rpt_begin, fn_rpt_people, fn_rpt_period, fn_rpt_group, fn_rpt_current_statuses). Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_rpt_diversity(jsonb)') is not null or to_regprocedure('wfo.fn_rpt_diversity_core(bigint,text,uuid,jsonb)') is not null
     or to_regprocedure('wfo.fn_rpt_div_rows(bigint,text,uuid,jsonb,date)') is not null or to_regprocedure('wfo.fn_rpt_div_chart(text,text,text,text,jsonb,integer,integer,text)') is not null then
    raise exception 'RPT_DIV_DRIFT: one of the functions already exists. Nothing was changed.'; end if;
  foreach v_t in array array['wfo.wfo_employee', 'wfo.wfo_employee_personal', 'admin.organization_location'] loop
    if to_regclass(v_t) is null then raise exception 'RPT_DIV_DRIFT: table % is missing. Nothing was changed.', v_t; end if;
  end loop;
  foreach v_c in array array['wfo.wfo_employee.employment_status', 'wfo.wfo_employee.hire_date', 'wfo.wfo_employee.work_location_id', 'wfo.wfo_employee.last_working_date', 'wfo.wfo_employee_personal.gender',
                             'wfo.wfo_employee_personal.date_of_birth', 'wfo.wfo_employee_personal.nationality', 'wfo.wfo_employee_personal.status', 'admin.organization_location.location_name'] loop
    if not exists (select 1 from information_schema.columns where table_schema = split_part(v_c, '.', 1) and table_name = split_part(v_c, '.', 2) and column_name = split_part(v_c, '.', 3)) then
      raise exception 'RPT_DIV_DRIFT: column % is missing. Nothing was changed.', v_c; end if;
  end loop;
end $preflight$;

-- Helper 1 (internal): one row of demographic facts per WORKING person in scope. Never granted to a user role.
create function wfo.fn_rpt_div_rows(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb, p_ref date)
returns table (employee_id uuid, gender text, age_group text, age_ord integer, nationality text, location_id uuid, location_name text)
language sql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  select e.employee_id,
         nullif(lower(btrim(pp.gender)), ''),
         case when pp.date_of_birth is null then null
              when extract(year from age(p_ref, pp.date_of_birth)) < 25 then 'Under 25' when extract(year from age(p_ref, pp.date_of_birth)) < 35 then '25-34'
              when extract(year from age(p_ref, pp.date_of_birth)) < 45 then '35-44' when extract(year from age(p_ref, pp.date_of_birth)) < 55 then '45-54' else '55 and over' end,
         case when pp.date_of_birth is null then null
              when extract(year from age(p_ref, pp.date_of_birth)) < 25 then 1 when extract(year from age(p_ref, pp.date_of_birth)) < 35 then 2
              when extract(year from age(p_ref, pp.date_of_birth)) < 45 then 3 when extract(year from age(p_ref, pp.date_of_birth)) < 55 then 4 else 5 end,
         nullif(lower(btrim(pp.nationality)), ''),
         l.id, l.location_name
    from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p
    join wfo.wfo_employee e on e.employee_id = p.employee_id and e.organization_id = p_org
    left join wfo.wfo_employee_personal pp on pp.employee_id = e.employee_id and pp.organization_id = p_org and pp.status
    left join admin.organization_location l on l.id = e.work_location_id and l.organization_id = p_org
   where e.employment_status = any (wfo.fn_rpt_current_statuses()) and (e.hire_date is null or e.hire_date <= p_ref)
$f$;

-- Helper 2 (internal): one chart. p_points = [{label,key,value=head count}] in display order. The under-5 rule is applied here by wfo.fn_rpt_group; `missing` is always set.
create function wfo.fn_rpt_div_chart(p_id text, p_title text, p_kind text, p_field text, p_points jsonb, p_missing integer, p_of integer, p_dimension text)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_g jsonb;
begin
  v_g := wfo.fn_rpt_group(coalesce(p_points, '[]'::jsonb), 5);
  return jsonb_build_object('id', p_id, 'title', p_title, 'kind', p_kind, 'unit', 'count',
    'series', jsonb_build_array(jsonb_build_object('name', 'People', 'points', coalesce(v_g -> 'points', '[]'::jsonb))),
    'missing', jsonb_build_object('count', p_missing, 'of', p_of, 'field', p_field), 'suppressed', coalesce((v_g ->> 'suppressed')::integer, 0),
    'note', 'Groups under 5 people are merged into Other, or hidden.', 'dimension', p_dimension);
end
$f$;

create function wfo.fn_rpt_diversity_core(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare
  v_from date; v_to date; v_pto date; v_ref date;
  v_total integer; v_prev integer; v_mg integer; v_md integer; v_mn integer; v_ml integer;
  v_charts jsonb := '[]'::jsonb; v_rows jsonb := '[]'::jsonb; v_c jsonb;
begin
  select d.d_from, d.d_to, d.p_to into v_from, v_to, v_pto from wfo.fn_rpt_period(p_filters) d;
  v_ref := least(v_to, current_date);

  select count(*), count(*) filter (where r.gender is null), count(*) filter (where r.age_group is null), count(*) filter (where r.nationality is null), count(*) filter (where r.location_id is null)
    into v_total, v_mg, v_md, v_mn, v_ml from wfo.fn_rpt_div_rows(p_org, p_scope, p_caller, p_filters, v_ref) r;
  -- Previous period: people working at the previous period's end (hired by then and not gone before it), in scope.
  select count(*) into v_prev from wfo.fn_rpt_people(p_org, p_scope, p_caller, p_filters) p join wfo.wfo_employee e on e.employee_id = p.employee_id and e.organization_id = p_org
   where e.hire_date is not null and e.hire_date <= v_pto and (e.last_working_date is null or e.last_working_date > v_pto);

  v_charts := jsonb_build_array(
    wfo.fn_rpt_div_chart('gender', 'Gender', 'donut', 'gender',
      (select coalesce(jsonb_agg(jsonb_build_object('label', initcap(replace(g.k, '_', ' ')), 'key', g.k, 'value', g.n) order by g.n desc, g.k), '[]'::jsonb)
         from (select r.gender as k, count(*) as n from wfo.fn_rpt_div_rows(p_org, p_scope, p_caller, p_filters, v_ref) r where r.gender is not null group by r.gender) g), v_mg, v_total, null),
    wfo.fn_rpt_div_chart('age_group', 'Age group', 'bars', 'date of birth',
      (select coalesce(jsonb_agg(jsonb_build_object('label', g.k, 'key', g.k, 'value', g.n) order by g.o), '[]'::jsonb)
         from (select r.age_group as k, r.age_ord as o, count(*) as n from wfo.fn_rpt_div_rows(p_org, p_scope, p_caller, p_filters, v_ref) r where r.age_group is not null group by r.age_group, r.age_ord) g), v_md, v_total, null),
    wfo.fn_rpt_div_chart('nationality', 'Nationality', 'bars', 'nationality',
      (select coalesce(jsonb_agg(jsonb_build_object('label', initcap(g.k), 'key', g.k, 'value', g.n) order by g.n desc, g.k), '[]'::jsonb)
         from (select r.nationality as k, count(*) as n from wfo.fn_rpt_div_rows(p_org, p_scope, p_caller, p_filters, v_ref) r where r.nationality is not null group by r.nationality) g), v_mn, v_total, null),
    wfo.fn_rpt_div_chart('location', 'Work location', 'bars', 'work location',
      (select coalesce(jsonb_agg(jsonb_build_object('label', g.nm, 'key', g.k::text, 'value', g.n) order by g.n desc, g.nm), '[]'::jsonb)
         from (select r.location_id as k, r.location_name as nm, count(*) as n from wfo.fn_rpt_div_rows(p_org, p_scope, p_caller, p_filters, v_ref) r where r.location_id is not null group by r.location_id, r.location_name) g), v_ml, v_total, 'work_location_id'));

  -- Table: every surviving group of every chart, with its share of the people placed on that dimension.
  for v_c in select x from jsonb_array_elements(v_charts) x loop
    v_rows := v_rows || coalesce((
      select jsonb_agg(jsonb_build_object('dimension', v_c ->> 'title', 'group', pt ->> 'label', 'count', (pt ->> 'value')::integer,
               'percent', case when (v_c -> 'missing' ->> 'of')::integer - (v_c -> 'missing' ->> 'count')::integer > 0
                               then round((pt ->> 'value')::numeric * 100 / ((v_c -> 'missing' ->> 'of')::integer - (v_c -> 'missing' ->> 'count')::integer), 1) end))
        from jsonb_array_elements(v_c -> 'series' -> 0 -> 'points') pt), '[]'::jsonb);
  end loop;

  return jsonb_build_object('code', 'DIVERSITY', 'scope', p_scope, 'period', jsonb_build_object('from', v_from, 'to', v_to),
    'kpis', jsonb_build_array(
      jsonb_build_object('key', 'total_people', 'label', 'People', 'value', v_total, 'unit', 'count', 'previous', v_prev, 'hint', 'Working employees in the selection.', 'drill', 'HEADCOUNT'),
      jsonb_build_object('key', 'missing_gender', 'label', 'No gender recorded', 'value', v_mg, 'unit', 'count', 'hint', 'People left out of the gender chart.', 'drill', 'DIVERSITY'),
      jsonb_build_object('key', 'missing_dob', 'label', 'No date of birth', 'value', v_md, 'unit', 'count', 'hint', 'People left out of the age chart.', 'drill', 'DIVERSITY'),
      jsonb_build_object('key', 'missing_nationality', 'label', 'No nationality', 'value', v_mn, 'unit', 'count', 'hint', 'People left out of the nationality chart.', 'drill', 'DIVERSITY')),
    'charts', v_charts,
    'table', jsonb_build_object('columns', jsonb_build_array(jsonb_build_object('key', 'dimension', 'label', 'Dimension', 'type', 'text'), jsonb_build_object('key', 'group', 'label', 'Group', 'type', 'text'),
        jsonb_build_object('key', 'count', 'label', 'People', 'type', 'number'), jsonb_build_object('key', 'percent', 'label', 'Share of people placed', 'type', 'percent')), 'rows', v_rows),
    'unavailable', jsonb_build_array(jsonb_build_object('label', 'Ethnicity, disability and veteran status', 'reason', 'These fields are not captured in the employee record.'),
                                     jsonb_build_object('label', 'Pay equity by gender', 'reason', 'Not offered: it would place an individual''s pay next to a protected attribute for small groups.')));
end
$f$;

create function wfo.fn_rpt_diversity(p_filters jsonb default '{}'::jsonb)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_org bigint; v_scope text; v_caller uuid;
begin
  -- fn_rpt_begin raises 28000 (no session), 42501 (must change password, or no READ on WFO_RPT_DIVERSITY) and takes the organization from admin.fn_caller_organization_id().
  select b.org, b.scope, b.caller_employee_id into v_org, v_scope, v_caller from wfo.fn_rpt_begin('DIVERSITY') b;
  return wfo.fn_rpt_diversity_core(v_org, v_scope, v_caller, coalesce(p_filters, '{}'::jsonb));
end
$f$;

revoke all on function wfo.fn_rpt_diversity(jsonb), wfo.fn_rpt_diversity_core(bigint, text, uuid, jsonb), wfo.fn_rpt_div_rows(bigint, text, uuid, jsonb, date),
  wfo.fn_rpt_div_chart(text, text, text, text, jsonb, integer, integer, text) from public, anon, authenticated;
grant execute on function wfo.fn_rpt_diversity(jsonb) to authenticated, service_role;
grant execute on function wfo.fn_rpt_diversity_core(bigint, text, uuid, jsonb), wfo.fn_rpt_div_rows(bigint, text, uuid, jsonb, date), wfo.fn_rpt_div_chart(text, text, text, text, jsonb, integer, integer, text) to service_role;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_rpt_diversity(jsonb)', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_rpt_diversity(jsonb)', 'execute')
     or has_function_privilege('anon', 'wfo.fn_rpt_diversity_core(bigint,text,uuid,jsonb)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_rpt_diversity_core(bigint,text,uuid,jsonb)', 'execute')
     or has_function_privilege('authenticated', 'wfo.fn_rpt_div_rows(bigint,text,uuid,jsonb,date)', 'execute') or has_function_privilege('anon', 'wfo.fn_rpt_div_rows(bigint,text,uuid,jsonb,date)', 'execute')
     or has_function_privilege('authenticated', 'wfo.fn_rpt_div_chart(text,text,text,text,jsonb,integer,integer,text)', 'execute') then
    raise exception 'RPT_DIV_POSTCHECK: the functions do not have the intended ACL. Rolling back.';
  end if;
  if exists (select 1 from pg_proc where oid in ('wfo.fn_rpt_diversity(jsonb)'::regprocedure, 'wfo.fn_rpt_diversity_core(bigint,text,uuid,jsonb)'::regprocedure) and not prosecdef) then
    raise exception 'RPT_DIV_POSTCHECK: a function is not SECURITY DEFINER. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112290000', 'wfo_rpt_diversity');
commit;
