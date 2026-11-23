-- Rollback for 20260926100000_foundation_domain_schemas.sql.
--
-- ⚠️ `DROP SCHEMA … RESTRICT`, NOT `CASCADE`. The forward migration creates the
--    three schemas EMPTY. If one of them now contains an object, something
--    moved into it after this migration ran, and dropping that with CASCADE
--    would take a table — possibly a financial one — with it. RESTRICT makes
--    that case an error you read, instead of a deletion you discover.
--
-- ⚠️ IT ALSO REVOKES THE DEFAULT PRIVILEGES FIRST. `alter default privileges`
--    entries are recorded against the schema; dropping the schema removes them,
--    but if the drop is refused (see above) the grants would otherwise survive
--    a "rollback" that did nothing else. Revoking first means a refused drop
--    leaves nothing behind but the schemas themselves.

begin;

alter default privileges in schema admin  revoke all on tables    from service_role;
alter default privileges in schema admin  revoke all on sequences from service_role;
alter default privileges in schema admin  revoke all on routines  from service_role;
alter default privileges in schema mfin   revoke all on tables    from service_role;
alter default privileges in schema mfin   revoke all on sequences from service_role;
alter default privileges in schema mfin   revoke all on routines  from service_role;
alter default privileges in schema wforce revoke all on tables    from service_role;
alter default privileges in schema wforce revoke all on sequences from service_role;
alter default privileges in schema wforce revoke all on routines  from service_role;

revoke usage on schema admin  from anon, authenticated, service_role;
revoke usage on schema mfin   from anon, authenticated, service_role;
revoke usage on schema wforce from anon, authenticated, service_role;

do $$
declare
  v_schema text;
  v_objects bigint;
begin
  foreach v_schema in array array['admin', 'mfin', 'wforce'] loop
    select count(*) into v_objects
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = v_schema;

    if v_objects > 0 then
      raise exception
        'Refusing to drop schema %: it contains % object(s). The forward migration created it empty, so something moved in afterwards. Move those objects out deliberately, then re-run this rollback.',
        v_schema, v_objects;
    end if;
  end loop;
end $$;

drop schema if exists admin  restrict;
drop schema if exists mfin   restrict;
drop schema if exists wforce restrict;

commit;

notify pgrst, 'reload schema';
