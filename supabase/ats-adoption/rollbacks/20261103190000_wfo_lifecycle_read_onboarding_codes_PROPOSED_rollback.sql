-- Rollback of 20261103190000: removes the two added codes from wfo policies, restoring ARRAY['WFO_HR_LIFECYCLE'...].
begin;
do $$
declare r record; v_sql text;
  v_rep constant text := '''WFO_HR_LIFECYCLE''::text, ''WFO_HR_ONBOARDING''::text, ''WFO_HR_OFFBOARDING''::text';
  v_old constant text := '''WFO_HR_LIFECYCLE''::text';
begin
  for r in select tablename, policyname, qual, with_check from pg_policies where schemaname = 'wfo'
           and (coalesce(qual, '') like '%' || v_rep || '%' or coalesce(with_check, '') like '%' || v_rep || '%') loop
    v_sql := format('alter policy %I on wfo.%I', r.policyname, r.tablename);
    if r.qual is not null then v_sql := v_sql || ' using (' || replace(r.qual, v_rep, v_old) || ')'; end if;
    if r.with_check is not null then v_sql := v_sql || ' with check (' || replace(r.with_check, v_rep, v_old) || ')'; end if;
    execute v_sql;
  end loop;
end $$;
notify pgrst, 'reload schema';
commit;
