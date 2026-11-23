select n.nspname,c.relname,c.relrowsecurity,c.relforcerowsecurity from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='ats' and c.relkind='r';
select schemaname,tablename,policyname,permissive,roles,cmd from pg_policies where schemaname='ats' order by tablename,policyname;
select grantee,table_name,privilege_type from information_schema.role_table_grants where table_schema='ats' and grantee in('anon','authenticated','PUBLIC') order by grantee,table_name;
