-- Promoted from supabase/ats-adoption/02_interface_code_fix_PROPOSED.sql (approved 2026-10-02).
-- wfo.wfo_project ONLY. SELECT/INSERT/UPDATE: WFO_PROJECTS (no interface row, always false) -> WFO_RES_PROJECT.
-- ⚠️ DELETE IS DELIBERATELY LEFT ON 'WFO_PROJECTS' so it stays inactive. Hard delete of projects is NOT approved.
-- The two RESTRICTIVE policies (active_organization_only, must_change_password_guard) are untouched.
-- FULL_ACCESS expands to CREATE/READ/UPDATE/DELETE in admin.fn_effective_interface_privileges.
-- DEFERRED (notes only): wfo_leave_request WFO_LEAVE->WFO_HR_LEAVE; wfo_requirement WFO_REQUIREMENTS->WFO_RES_REQUIREMENT;
--   wfo_onboarding_item WFO_ONBOARDING->WFO_HR_LIFECYCLE; wfo_knowledge_article WFO_KNOWLEDGE->WFO_CFG_KNOWLEDGE.
-- Rollback: supabase/rollbacks/<this file>_rollback.sql
do $preflight$
begin
  if (select count(*) from pg_policies
      where schemaname = 'wfo' and tablename = 'wfo_project'
        and policyname in ('wfo_project_select','wfo_project_insert','wfo_project_update','wfo_project_delete')
        and coalesce(qual,'') || coalesce(with_check,'') like '%''WFO_PROJECTS''%') <> 4 then
    raise exception 'Expected the 4 wfo_project policies to name WFO_PROJECTS. Live has drifted. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where interface_code = 'WFO_PROJECTS') then
    raise exception 'WFO_PROJECTS now exists as an interface, so the DELETE rule would no longer be inert. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_RES_PROJECT') then
    raise exception 'WFO_RES_PROJECT does not exist. Nothing was changed.';
  end if;
end $preflight$;

alter policy wfo_project_select on wfo.wfo_project
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RES_PROJECT'], 'READ'));
alter policy wfo_project_insert on wfo.wfo_project
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RES_PROJECT'], 'CREATE'));
alter policy wfo_project_update on wfo.wfo_project
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RES_PROJECT'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RES_PROJECT'], 'UPDATE'));
-- wfo_project_delete: intentionally NOT altered.

do $postcheck$
begin
  if (select count(*) from pg_policies where schemaname='wfo' and tablename='wfo_project'
      and policyname in ('wfo_project_select','wfo_project_insert','wfo_project_update')
      and coalesce(qual,'')||coalesce(with_check,'') like '%''WFO_RES_PROJECT''%'
      and coalesce(qual,'')||coalesce(with_check,'') not like '%''WFO_PROJECTS''%') <> 3 then
    raise exception 'Postcondition failed: select/insert/update not all on WFO_RES_PROJECT. Rolling back.';
  end if;
  if not exists (select 1 from pg_policies where schemaname='wfo' and tablename='wfo_project'
      and policyname='wfo_project_delete' and qual like '%''WFO_PROJECTS''%') then
    raise exception 'Postcondition failed: delete rule moved off WFO_PROJECTS. Rolling back.';
  end if;
end $postcheck$;