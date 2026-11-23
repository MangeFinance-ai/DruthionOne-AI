-- ROLLBACK for 06_wfo_onboarding_offboarding_interfaces_PROPOSED.sql.
-- Deletes the two new interface rows and restores WFO_HR_LIFECYCLE (interface_id 68) to active.
-- Does not touch admin.role_interface_privilege in either direction -- the forward file never
-- wrote to it, so there is nothing to undo there.

begin;

do $preflight$
begin
  if not exists (select 1 from admin.application_interface where interface_code in ('WFO_HR_ONBOARDING', 'WFO_HR_OFFBOARDING')) then
    raise exception '06_wfo_onboarding_offboarding_interfaces_PROPOSED.sql does not appear to be applied. Nothing was changed.';
  end if;
end $preflight$;

DELETE FROM admin.application_interface WHERE interface_code IN ('WFO_HR_ONBOARDING', 'WFO_HR_OFFBOARDING');

UPDATE admin.application_interface
SET status = true, updated_at = now()
WHERE interface_id = 68 AND interface_code = 'WFO_HR_LIFECYCLE';

do $postcheck$
begin
  if exists (select 1 from admin.application_interface where interface_code in ('WFO_HR_ONBOARDING', 'WFO_HR_OFFBOARDING')) then
    raise exception 'Postcondition failed: the new interface rows still exist.';
  end if;
  if (select status from admin.application_interface where interface_id = 68) <> true then
    raise exception 'Postcondition failed: WFO_HR_LIFECYCLE was not restored to active.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261018110000';

commit;
