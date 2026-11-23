-- Read-only checks for supabase/ats-adoption/admin_03_integrations_PROPOSED.sql.
-- Safe to run against any environment, before or after the file is applied. Changes nothing.

-- 1. Before applying: Vault is installed, with the functions the file calls. Expect three trues.
select
  exists (select 1 from pg_extension where extname = 'supabase_vault') as vault_installed,
  to_regprocedure('vault.create_secret(text,text,text,uuid)') is not null
    and to_regprocedure('vault.update_secret(uuid,text,text,text,uuid)') is not null as vault_functions,
  to_regclass('vault.decrypted_secrets') is not null as vault_view;

-- 2. The screen is registered once, navigable, in ROOT/ADMIN. Expect one row.
select ai.interface_id, ai.interface_code, ai.route, ai.component_key, ai.is_navigable, ai.display_order, ai.status, m.module_code
from admin.application_interface ai
join admin.application a on a.application_id = ai.application_id
join admin.application_module m on m.module_id = ai.module_id
where ai.interface_code = 'INTEGRATIONS' and a.application_code = 'ROOT';

-- 3. Who holds what on INTEGRATIONS. Empty until admin_03_integrations_grants_REVIEW.sql is applied.
select r.role_code, p.privilege_code, rip.effect, rip.status
from admin.role_interface_privilege rip
join admin.application_interface ai on ai.interface_id = rip.interface_id
join admin.role r on r.role_id = rip.role_id
join admin.privilege p on p.privilege_id = rip.privilege_id
where ai.interface_code = 'INTEGRATIONS'
order by r.role_code, p.privilege_code;

-- 4. Both tables are closed: RLS on, no policies, no client privileges. Expect rls true, policies 0, client_select false.
select c.relname,
       c.relrowsecurity as rls,
       (select count(*) from pg_policies p where p.schemaname = 'admin' and p.tablename = c.relname) as policies,
       has_table_privilege('authenticated', c.oid, 'select') or has_table_privilege('anon', c.oid, 'select') as client_select
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'admin' and c.relname in ('organization_integration', 'integration_oauth_state');

-- 5. Only fn_integration_list is callable by a signed-in user; every other function by the service role alone.
select p.proname,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated,
       has_function_privilege('anon', p.oid, 'execute') as anon,
       has_function_privilege('service_role', p.oid, 'execute') as service_role,
       p.prosecdef as security_definer
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.proname like 'fn_integration%'
order by p.proname;

-- 6. Connections per provider, and that every secret they point to exists. Expect orphaned_secret_refs 0.
select oi.provider_code, oi.status, count(*) as organizations,
       count(*) filter (where oi.secret_id is not null and not exists (select 1 from vault.secrets s where s.id = oi.secret_id)) as orphaned_secret_refs
from admin.organization_integration oi
group by oi.provider_code, oi.status
order by oi.provider_code;

-- 7. No integration secret in Vault without a connection pointing at it. Expect 0.
select count(*) as unreferenced_integration_secrets
from vault.secrets s
where s.name like 'integration/%'
  and not exists (select 1 from admin.organization_integration oi where oi.secret_id = s.id);

-- 8. Pending Google authorizations; expired ones are removed on the next authorization. Expect few.
select provider_code, count(*) as pending, count(*) filter (where expires_at < now()) as expired
from admin.integration_oauth_state
group by provider_code;
