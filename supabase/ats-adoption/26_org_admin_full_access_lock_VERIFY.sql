-- READ-ONLY. Verify file 26 on the live project. Nothing here writes. (Refusals themselves are proven in tests/rbac_26_TEST.sql on a local database;
-- do NOT try to reduce a real grant on production to "see it refuse".)
select version, name from supabase_migrations.schema_migrations where version = '20261031110000';
-- 6 rows, all deferrable and initially deferred
select tgname, c.relname as on_table, tgdeferrable, tginitdeferred from pg_trigger t join pg_class c on c.oid = t.tgrelid
where tgname like 'trg\_org\_admin\_lock\_%' and not tgisinternal order by 1;
-- must be empty: a lock function callable by the app
select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.proname like 'fn\_org\_admin\_lock\_%' and (has_function_privilege('authenticated', p.oid, 'execute') or has_function_privilege('anon', p.oid, 'execute'));
-- must be empty: the rule holds today (same checks as file 24 VERIFY items 2 and 3)
select r.role_code, ai.interface_code, p.privilege_code as missing_privilege
from admin.fn_org_admin_target_grants() t join admin.role r on r.role_id = t.role_id join admin.application_interface ai on ai.interface_id = t.interface_id join admin.privilege p on p.privilege_id = t.privilege_id
where not exists (select 1 from admin.role_interface_privilege x where x.role_id = t.role_id and x.interface_id = t.interface_id and x.privilege_id = t.privilege_id and x.effect = 'ALLOW' and x.status);
