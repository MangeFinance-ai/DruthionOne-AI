-- Rollback for supabase/ats-adoption/admin_03_integrations_PROPOSED.sql
--
-- Removes the Integrations screen, every organization's connections, their Vault secrets,
-- any pending Google authorizations, and any grants administrators made on INTEGRATIONS.
--
-- ⚠️ CONNECTIONS ARE DELETED ROW BY ROW BEFORE THE TABLE IS DROPPED. `drop table` does not
--    fire row triggers, so dropping first would leave every Stripe key and Google refresh
--    token behind in Vault. Deleting fires trg_organization_integration_drop_secret for
--    each row; the postcheck then confirms no integration secret is left.
-- ⚠️ Removing grants is the one thing here that is not a pure inverse of the forward file
--    (which created none). The interface cannot be deleted while grant rows reference it.
--    The preflight reports how many go, so the operator sees it first.
-- ⚠️ Disconnecting here does not revoke anything at Google or Stripe. Revoke keys there
--    too if they should stop working everywhere.

begin;

do $$
declare v_connections int; v_grants int; v_user_roles int;
begin
  if to_regclass('admin.organization_integration') is null
     and not exists (select 1 from admin.application_interface where interface_code = 'INTEGRATIONS') then
    raise exception 'admin_03 rollback: nothing from admin_03 exists. Nothing to roll back.'
      using errcode = 'P0002', hint = 'admin_03_rollback:nothing_to_do';
  end if;
  select count(*) into v_connections from admin.organization_integration;
  select count(*) into v_grants from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id where ai.interface_code = 'INTEGRATIONS';
  select count(*) into v_user_roles from admin.user_role ur
  join admin.application_interface ai on ai.interface_id = ur.interface_id where ai.interface_code = 'INTEGRATIONS';
  raise notice 'admin_03 rollback: removing % connection(s) and their secrets, % grant row(s), % interface-scoped user_role row(s).',
    v_connections, v_grants, v_user_roles;
end $$;

-- Row by row, so the trigger removes each Vault secret.
delete from admin.organization_integration;
delete from admin.integration_oauth_state;

drop function admin.fn_integration_oauth_take(text);
drop function admin.fn_integration_oauth_begin(text, bigint, text, uuid, text, text);
drop function admin.fn_integration_remove(bigint, text);
drop function admin.fn_integration_record_check(bigint, text, boolean, text, jsonb);
drop function admin.fn_integration_secret(bigint, text);
drop function admin.fn_integration_store(bigint, text, jsonb, text, text, uuid, boolean, text);
drop function admin.fn_integration_list(bigint);

drop table admin.integration_oauth_state;
drop table admin.organization_integration;  -- takes the trigger with it
drop function admin.fn_organization_integration_drop_secret();

delete from admin.role_interface_privilege
where interface_id in (select interface_id from admin.application_interface where interface_code = 'INTEGRATIONS');
delete from admin.user_role
where interface_id in (select interface_id from admin.application_interface where interface_code = 'INTEGRATIONS');
delete from admin.application_interface where interface_code = 'INTEGRATIONS';

do $$
begin
  if exists (select 1 from admin.application_interface where interface_code = 'INTEGRATIONS') then
    raise exception 'admin_03 rollback postcheck: INTEGRATIONS still present. Rolled back.'
      using errcode = '23514', hint = 'admin_03_rollback:postcheck_interface';
  end if;
  if exists (select 1 from vault.secrets where name like 'integration/%') then
    raise exception 'admin_03 rollback postcheck: integration secrets are still in Vault. Rolled back.'
      using errcode = '23514', hint = 'admin_03_rollback:postcheck_vault';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
