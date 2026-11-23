-- Rollback for 20260930110200_wfo_skill_catalog_self_read.sql
begin;
drop policy if exists wfo_skill_select on wfo.wfo_skill;
-- ⚠️ RESTORES TO WFO_CFG_SKILL ONLY -- the state right before this migration, assuming
--    20260930110000_wfo_p1_foundation.sql (which renamed WFO_SKILLS to WFO_CFG_SKILL) is still
--    applied. If that migration is ALSO being rolled back, run its rollback AFTER this one.
create policy wfo_skill_select on wfo.wfo_skill
  for select
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_SKILL']::text[], 'READ'));
commit;
notify pgrst, 'reload schema';
