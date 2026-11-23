-- Druthion One -- let anyone who holds WFO_MY_SKILL READ see the skill CATALOGUE (wfo_skill), so
-- the My Profile Skills tab's "add a skill" picker and its existing-skill labels resolve for an
-- ordinary employee, who does not hold WFO_CFG_SKILL (the settings page's org-tier grant).
--
-- ⚠️ CATALOGUE READ ONLY. This does not touch CREATE/UPDATE/DELETE on wfo_skill (still
--    WFO_CFG_SKILL-gated), and does not touch wfo_employee_skill (an employee's own skill
--    assignments, already self-scoped from the prior migration). A skill's NAME is not sensitive;
--    withholding it would only make the picker this build asks for non-functional.
--
-- Schema: wfo. Reversible:
--   supabase/rollbacks/20260930110200_wfo_skill_catalog_self_read_rollback.sql

begin;

set local check_function_bodies = off;

do $$
begin
  if not exists (select 1 from pg_policy where polrelid = 'wfo.wfo_skill'::regclass and polname = 'wfo_skill_select') then
    raise exception 'wfo.wfo_skill_select policy not found. Nothing was changed.';
  end if;
end $$;

drop policy if exists wfo_skill_select on wfo.wfo_skill;
create policy wfo_skill_select on wfo.wfo_skill
  for select
  using (
    admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_SKILL']::text[], 'READ')
    or admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_SKILL']::text[], 'READ')
  );

do $$
begin
  if not exists (select 1 from pg_policy where polrelid = 'wfo.wfo_skill'::regclass and polname = 'wfo_skill_select') then
    raise exception 'POST-CONDITION FAILED: wfo_skill_select policy is missing after the swap.';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';
