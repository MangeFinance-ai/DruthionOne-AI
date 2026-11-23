-- 20261103190000 — Lifecycle read policies recognise the split Onboarding / Offboarding interfaces.
--
-- Problem: migration 110000 split WFO_HR_LIFECYCLE into WFO_HR_ONBOARDING and WFO_HR_OFFBOARDING, and 08 taught the
-- lifecycle FUNCTIONS (fn_start_employee_journey and friends) to accept all three codes. The table RLS policies on
-- the lifecycle tables (wfo_employee_process, wfo_lifecycle_task, wfo_lifecycle_requirement, dependencies, evidence,
-- approvals, process templates) still name only ARRAY['WFO_HR_LIFECYCLE']. A role holding WFO_HR_ONBOARDING can start
-- a journey but cannot read it back: the journey board is empty and the new journey shows "Journey not found".
--
-- Fix: every policy in schema wfo whose USING or WITH CHECK names 'WFO_HR_LIFECYCLE' and not yet the new codes gets
-- 'WFO_HR_ONBOARDING' and 'WFO_HR_OFFBOARDING' added next to it, via ALTER POLICY. Nothing else in any expression
-- changes; WFO_HR_LIFECYCLE stays so roles still holding it keep working. Idempotent: a second run changes nothing.
-- Rollback: rollbacks/20261103190000_..._rollback.sql removes the two added codes the same way.

begin;

do $$
declare
  r record;
  v_new_qual text;
  v_new_check text;
  v_sql text;
  v_n int := 0;
  v_old constant text := '''WFO_HR_LIFECYCLE''::text';
  v_rep constant text := '''WFO_HR_LIFECYCLE''::text, ''WFO_HR_ONBOARDING''::text, ''WFO_HR_OFFBOARDING''::text';
begin
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_HR_ONBOARDING')
     or not exists (select 1 from admin.application_interface where interface_code = 'WFO_HR_OFFBOARDING') then
    raise exception 'WFO_HR_ONBOARDING / WFO_HR_OFFBOARDING interfaces not found -- migration 110000 does not appear to be applied. Nothing was changed.';
  end if;

  for r in
    select tablename, policyname, qual, with_check
    from pg_policies
    where schemaname = 'wfo'
      and (coalesce(qual, '') like '%' || v_old || '%' or coalesce(with_check, '') like '%' || v_old || '%')
      and coalesce(qual, '') not like '%WFO_HR_ONBOARDING%'
      and coalesce(with_check, '') not like '%WFO_HR_ONBOARDING%'
  loop
    v_new_qual := case when r.qual is null then null else replace(r.qual, v_old, v_rep) end;
    v_new_check := case when r.with_check is null then null else replace(r.with_check, v_old, v_rep) end;
    v_sql := format('alter policy %I on wfo.%I', r.policyname, r.tablename);
    if v_new_qual is not null then v_sql := v_sql || ' using (' || v_new_qual || ')'; end if;
    if v_new_check is not null then v_sql := v_sql || ' with check (' || v_new_check || ')'; end if;
    execute v_sql;
    v_n := v_n + 1;
    raise notice 'updated policy wfo.%.%', r.tablename, r.policyname;
  end loop;

  if v_n = 0 then
    raise notice 'No policies needed updating (already applied, or none name WFO_HR_LIFECYCLE).';
  else
    raise notice '% policies updated.', v_n;
  end if;

  -- Postcheck: no wfo policy may still name WFO_HR_LIFECYCLE without the onboarding code.
  if exists (
    select 1 from pg_policies where schemaname = 'wfo'
      and (coalesce(qual, '') like '%' || v_old || '%' or coalesce(with_check, '') like '%' || v_old || '%')
      and coalesce(qual, '') || coalesce(with_check, '') not like '%WFO_HR_ONBOARDING%'
  ) then
    raise exception 'Postcheck failed: a wfo policy still names only WFO_HR_LIFECYCLE. Rolled back.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;

-- Verify (read-only): every lifecycle policy now lists all three codes.
-- select tablename, policyname, cmd, qual, with_check from pg_policies
--  where schemaname = 'wfo' and (qual ilike '%WFO_HR_%BOARDING%' or with_check ilike '%WFO_HR_%BOARDING%') order by 1, 2;
