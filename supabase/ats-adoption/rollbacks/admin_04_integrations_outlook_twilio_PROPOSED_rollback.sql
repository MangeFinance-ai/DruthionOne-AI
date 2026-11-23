-- Rollback for supabase/ats-adoption/admin_04_integrations_outlook_twilio_PROPOSED.sql.
-- Restores the admin_03 provider lists and drops admin.fn_integration_rotate_secret.
--
-- ⚠️ REFUSES WHILE AN OUTLOOK OR TWILIO CONNECTION EXISTS. The old CHECK would not accept those
--    rows, and deleting them here would silently disconnect an organization (and, through the
--    admin_03 trigger, destroy its Vault secret). Disconnect them in Administration → Integrations
--    first, or delete them deliberately, then run this again. Pending Outlook OAuth states are
--    short-lived and worthless, so those are removed.

begin;

do $$
declare v_count int;
begin
  select count(*) into v_count from admin.organization_integration where provider_code in ('OUTLOOK', 'TWILIO');
  if v_count > 0 then
    raise exception 'admin_04 rollback: % Outlook/Twilio connection(s) still exist. Disconnect them first. Nothing was changed.', v_count
      using errcode = '55000', hint = 'admin_04_rollback:connections_exist';
  end if;
end $$;

delete from admin.integration_oauth_state where provider_code <> 'GOOGLE';

drop function if exists admin.fn_integration_rotate_secret(bigint, text, text);

alter table admin.integration_oauth_state
  drop constraint integration_oauth_state_provider_code_check,
  add constraint integration_oauth_state_provider_code_check check (provider_code in ('GOOGLE'));

alter table admin.organization_integration
  drop constraint organization_integration_provider_code_check,
  add constraint organization_integration_provider_code_check check (provider_code in ('GOOGLE', 'STRIPE', 'MAPBOX'));

notify pgrst, 'reload schema';

commit;
