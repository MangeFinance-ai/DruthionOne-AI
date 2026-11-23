-- Adds only self-profile access. A user can never create or read another
-- person's profile through WFO_PROFILE; Resources remains the staff surface.
begin;
drop policy if exists wfo_profile_read on wfo.wfo_person;
drop policy if exists wfo_profile_create on wfo.wfo_person;
drop policy if exists wfo_profile_update on wfo.wfo_person;
create policy wfo_profile_read on wfo.wfo_person for select to authenticated using (auth_user_id = auth.uid() and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROFILE'], 'READ'));
create policy wfo_profile_create on wfo.wfo_person for insert to authenticated with check (auth_user_id = auth.uid() and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROFILE'], 'CREATE'));
create policy wfo_profile_update on wfo.wfo_person for update to authenticated using (auth_user_id = auth.uid() and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROFILE'], 'UPDATE')) with check (auth_user_id = auth.uid() and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROFILE'], 'UPDATE'));
commit;
