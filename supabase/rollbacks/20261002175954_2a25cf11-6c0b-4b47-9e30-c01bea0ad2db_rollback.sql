-- Rollback for 20261002175954_2a25cf11-6c0b-4b47-9e30-c01bea0ad2db.sql (was ats-adoption/02_interface_code_fix_PROPOSED.sql; wfo_project only). NOT RUN.
-- Restores SELECT/INSERT/UPDATE to the original, always-false 'WFO_PROJECTS'. DELETE was never changed.
begin;
do $preflight$
begin
  if (select count(*) from pg_policies where schemaname='wfo' and tablename='wfo_project'
      and policyname in ('wfo_project_select','wfo_project_insert','wfo_project_update')
      and coalesce(qual,'')||coalesce(with_check,'') like '%''WFO_RES_PROJECT''%') <> 3 then
    raise exception 'Expected 3 wfo_project policies on WFO_RES_PROJECT. Live has drifted. Nothing was changed.';
  end if;
end $preflight$;

alter policy wfo_project_select on wfo.wfo_project
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROJECTS'], 'READ'));
alter policy wfo_project_insert on wfo.wfo_project
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROJECTS'], 'CREATE'));
alter policy wfo_project_update on wfo.wfo_project
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROJECTS'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROJECTS'], 'UPDATE'));
commit;
