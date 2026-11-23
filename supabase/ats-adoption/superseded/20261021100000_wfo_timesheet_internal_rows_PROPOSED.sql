-- SUPERSEDED — NOT NEEDED LIVE. Do not apply.
-- Live verification on 2026-10-21: project_id is already nullable and
-- wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid) exists. The actual
-- fix is frontend serialization: preserve INTERNAL project_id as JSON null,
-- rather than coercing it to the string "null". This proposal's function check
-- also incorrectly used to_regclass (relations only); function signatures must
-- be checked with to_regprocedure.
-- Original proposal for INTERNAL / project-less timesheet entries follows.
-- The live save helper already accepts project_id = NULL and the 20261014233221 FK
-- targets mfin.project(id), but the hand-created entry table retained NOT NULL from
-- 01_wfo_project_timesheet.sql. This forward-only change relaxes only that column.
-- Do not apply automatically; owner applies in SQL Editor after reviewing the preflight.
begin;

do $preflight$
declare
  v_differences text[] := array[]::text[];
  v_project_attnotnull boolean;
  v_fk_target text;
  v_guard_enabled boolean;
  v_total_enabled boolean;
  v_helper text;
begin
  if to_regclass('wfo.wfo_timesheet_entry') is null then
    v_differences := array_append(v_differences, 'missing table wfo.wfo_timesheet_entry');
  end if;
  -- Functions live in pg_proc; to_regclass only resolves relations.
  if to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)') is null then
    v_differences := array_append(v_differences, 'missing function wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)');
  else
    select pg_get_functiondef('wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)'::regprocedure)
      into v_helper;
    if position('v_e.project_id is null' in lower(v_helper)) = 0 then
      v_differences := array_append(v_differences, 'helper no longer contains the project-less NULL branch');
    end if;
  end if;

  select a.attnotnull into v_project_attnotnull
  from pg_attribute a
  where a.attrelid = to_regclass('wfo.wfo_timesheet_entry')
    and a.attname = 'project_id' and a.attnum > 0 and not a.attisdropped;
  if not found then
    v_differences := array_append(v_differences, 'missing column wfo.wfo_timesheet_entry.project_id');
  elsif v_project_attnotnull is distinct from true then
    v_differences := array_append(v_differences, format('expected project_id NOT NULL before fix; observed attnotnull=%s', v_project_attnotnull));
  end if;

  select format('%I.%I(%s)', rn.nspname, r.relname,
                (select string_agg(quote_ident(a.attname), ',' order by k.ord)
                   from unnest(c.confkey) with ordinality k(attnum, ord)
                   join pg_attribute a on a.attrelid = c.confrelid and a.attnum = k.attnum))
    into v_fk_target
  from pg_constraint c
  join pg_class r on r.oid = c.confrelid
  join pg_namespace rn on rn.oid = r.relnamespace
  where c.conrelid = to_regclass('wfo.wfo_timesheet_entry')
    and c.conname = 'wfo_timesheet_entry_project_fkey' and c.contype = 'f';
  if v_fk_target is distinct from 'mfin.project(id)' then
    v_differences := array_append(v_differences, format('expected FK wfo_timesheet_entry_project_fkey -> mfin.project(id); observed %s', coalesce(v_fk_target, 'missing')));
  end if;

  select t.tgenabled in ('O','A') into v_guard_enabled
  from pg_trigger t
  where t.tgrelid = to_regclass('wfo.wfo_timesheet_entry')
    and t.tgname = 'trg_wfo_timesheet_entry_guard' and not t.tgisinternal;
  if v_guard_enabled is distinct from true then
    v_differences := array_append(v_differences, format('expected enabled trigger trg_wfo_timesheet_entry_guard; observed enabled=%s', coalesce(v_guard_enabled::text, 'missing')));
  end if;

  select t.tgenabled in ('O','A') into v_total_enabled
  from pg_trigger t
  where t.tgrelid = to_regclass('wfo.wfo_timesheet_entry')
    and t.tgname = 'trg_wfo_timesheet_entry_total' and not t.tgisinternal;
  if v_total_enabled is distinct from true then
    v_differences := array_append(v_differences, format('expected enabled trigger trg_wfo_timesheet_entry_total; observed enabled=%s', coalesce(v_total_enabled::text, 'missing')));
  end if;

  if cardinality(v_differences) > 0 then
    raise exception 'WFO_TS_INTERNAL_SCHEMA_DRIFT: refusing schema change. Differences: %', array_to_string(v_differences, '; ')
      using errcode = '55000';
  end if;
end
$preflight$;

alter table wfo.wfo_timesheet_entry alter column project_id drop not null;

do $postcheck$
begin
  if (select a.attnotnull from pg_attribute a
      where a.attrelid = 'wfo.wfo_timesheet_entry'::regclass
        and a.attname = 'project_id' and a.attnum > 0 and not a.attisdropped) then
    raise exception 'WFO_TS_INTERNAL_POSTCHECK_FAILED: project_id is still NOT NULL.' using errcode = '55000';
  end if;
  if not exists (select 1 from pg_constraint c
                 where c.conrelid = 'wfo.wfo_timesheet_entry'::regclass
                   and c.conname = 'wfo_timesheet_entry_project_fkey' and c.contype = 'f') then
    raise exception 'WFO_TS_INTERNAL_POSTCHECK_FAILED: project FK is missing.' using errcode = '55000';
  end if;
end
$postcheck$;

notify pgrst, 'reload schema';
commit;
