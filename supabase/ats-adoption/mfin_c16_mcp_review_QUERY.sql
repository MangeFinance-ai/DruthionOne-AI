-- READ-ONLY. C16_DRIFT #23: security review of the teammates' MCP migrations (mfin_mcp_001 … 006, applied 2026-10-25,
-- not in any branch of origin). Selects only. Run each query separately and send the results: query 1's `definition`
-- column is what the review reads.
--
-- The standard every client-callable function must meet (WFO-RULES.md, C16 checklist F):
--   SECURITY DEFINER with a fixed search_path; EXECUTE for authenticated only (not PUBLIC, not anon); inside, it re-checks
--   admin.fn_caller_organization_id(), admin.fn_session_must_change_password() and
--   admin.fn_has_interface_privilege_in_org(...) (or a wrapper that does: mfin.fn_mfin_read_org / fn_mfin_write_org /
--   fn_mfin_privileged_orgs), and scopes every row it reads or writes to that organization.
-- The has_* columns only say whether the text is there; the reading of `definition` decides.

-- 1. The six mfin.fn_mfin_mcp_* that authenticated may execute: attributes, what their text calls, the full definition.
select p.oid::regprocedure as fn, md5(p.prosrc) as md5, p.prosecdef as security_definer, p.proconfig as settings,
       has_function_privilege('anon', p.oid, 'execute') as anon_exec,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_exec,
       exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0 and a.privilege_type = 'EXECUTE') as public_exec,
       p.prosrc ~ 'auth\.uid\(\)'                                   as has_auth_uid,
       p.prosrc ~ 'fn_caller_organization_id'                       as has_caller_org,
       p.prosrc ~ 'fn_session_must_change_password'                 as has_password_guard,
       p.prosrc ~ 'fn_has_interface_privilege_in_org'               as has_privilege_check,
       p.prosrc ~ 'fn_mfin_(read|write)_org|fn_mfin_privileged_orgs' as has_mfin_org_wrapper,
       p.prosrc ~ 'fn_is_confirmed_administrator'                   as has_admin_check,
       pg_get_functiondef(p.oid) as definition
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and p.proname like 'fn\_mfin\_mcp\_%'
order by p.proname;

-- 2. Schema mfin_mcp: every function, and whether any client can execute it (expect anon_exec / authenticated_exec /
--    public_exec all false), plus SECURITY DEFINER without a fixed search_path (expect none).
select p.oid::regprocedure as fn, p.prosecdef as security_definer, p.proconfig as settings,
       has_function_privilege('anon', p.oid, 'execute') as anon_exec,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_exec,
       exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0 and a.privilege_type = 'EXECUTE') as public_exec,
       p.prosecdef and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%') as definer_without_search_path
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin_mcp'
order by 1;

-- 3. Schema mfin_mcp: tables — RLS, and what clients may do with them (expect RLS on, and no client privileges unless a
--    reviewed policy needs them).
select c.oid::regclass as tbl, c.relrowsecurity as rls_enabled, c.relforcerowsecurity as rls_forced,
       (select count(*) from pg_policies pp where pp.schemaname = 'mfin_mcp' and pp.tablename = c.relname) as policies,
       has_table_privilege('anon', c.oid, 'select') as anon_select, has_table_privilege('authenticated', c.oid, 'select') as auth_select,
       has_table_privilege('authenticated', c.oid, 'insert') or has_table_privilege('authenticated', c.oid, 'update')
         or has_table_privilege('authenticated', c.oid, 'delete') as auth_write
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'mfin_mcp' and c.relkind in ('r', 'p')
order by 1;

-- 4. Is the schema itself exposed? (usage for anon / authenticated; and whether PostgREST serves it — pgrst.db_schemas is a
--    project setting, so check Settings → API → Exposed schemas by hand.)
select n.nspname, has_schema_privilege('anon', n.oid, 'usage') as anon_usage, has_schema_privilege('authenticated', n.oid, 'usage') as auth_usage
from pg_namespace n where n.nspname = 'mfin_mcp';
