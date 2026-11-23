-- ROLLBACK for file 68 (employee_project_policies, ledger 20261112280000). PROPOSED, NOT APPLIED. Restores the four policies from wfo.c68_backup (HR employee privilege only).
begin;
do $preflight$ begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112280000') then raise exception 'EMPPOL_ROLLBACK_DRIFT: ledger row 20261112280000 is not there. Nothing was changed.'; end if;
  if to_regclass('wfo.c68_backup') is null or (select count(*) from wfo.c68_backup) <> 4 then raise exception 'EMPPOL_ROLLBACK_DRIFT: the saved policies are missing. Nothing was changed.'; end if;
end $preflight$;
do $restore$ declare r record; begin
  for r in select * from wfo.c68_backup loop
    execute format('drop policy %I on wfo.wfo_employee_project', r.policyname);
    execute format('create policy %I on wfo.wfo_employee_project for %s %s %s', r.policyname, r.cmd,
      case when r.qual is not null then 'using (' || r.qual || ')' else '' end, case when r.with_check is not null then 'with check (' || r.with_check || ')' else '' end);
  end loop;
end $restore$;
drop table wfo.c68_backup;
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261112280000';
commit;
