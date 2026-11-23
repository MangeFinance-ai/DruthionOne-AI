-- Rollback for 20260929100200_provision_organization.sql
--
-- Drops fn_provision_organization. Nothing it wrote is undone: organizations, entitlement rows
-- and organization_role enablements created through it are real rows created by the routines it
-- delegates to, and removing them is an organization-lifecycle decision, not a schema rollback.
--
-- ⚠️ THE FRONTEND MUST BE REVERTED WITH THIS. Organization Hub's create path calls this RPC; with
--    the function gone the "Create Organization" flow fails at submit. Revert
--    src/features/organizations/services/organization.service.ts to the two-call shape
--    (fn_provider_create_organization / fn_create_descendant_organization) before running this.

begin;

drop function if exists admin.fn_provision_organization(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[]);

commit;

notify pgrst, 'reload schema';
