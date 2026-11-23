-- SUPERSEDED — paired with a proposal that was not needed live. Do not run.
-- Live already has nullable project_id; the frontend JSON null serialization
-- fix is the actual correction. Retained only as proposal history.
-- Rollback for 20261021100000_wfo_timesheet_internal_rows_PROPOSED.sql.
-- Refuses if any project-less entries were saved after the fix; preserve that data and fix forward.
begin;

do $preflight$
declare
  v_null_rows bigint;
  v_differences text[] := array[]::text[];
begin
  if to_regclass('wfo.wfo_timesheet_entry') is null then
    v_differences := array_append(v_differences, 'missing table wfo.wfo_timesheet_entry');
  else
    if not exists (select 1 from pg_attribute a where a.attrelid = 'wfo.wfo_timesheet_entry'::regclass
                   and a.attname = 'project_id' and a.attnum > 0 and not a.attisdropped and not a.attnotnull) then
      v_differences := array_append(v_differences, 'project_id is not nullable; migration is not present or schema drifted');
    end if;
    select count(*) into v_null_rows from wfo.wfo_timesheet_entry where project_id is null;
    if v_null_rows > 0 then
      v_differences := array_append(v_differences, format('%s project-less entry row(s) exist; refusing to make their data invalid', v_null_rows));
    end if;
  end if;
  if cardinality(v_differences) > 0 then
    raise exception 'WFO_TS_INTERNAL_ROLLBACK_REFUSED: %', array_to_string(v_differences, '; ')
      using errcode = '55000';
  end if;
end
$preflight$;

alter table wfo.wfo_timesheet_entry alter column project_id set not null;
notify pgrst, 'reload schema';
commit;
