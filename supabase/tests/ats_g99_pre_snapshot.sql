-- TEST ONLY — 99 scratch databases (run_all.sh: ${DB}_g99, ${DB}_g99ro). Runs right before 99 (after 90-93 and their
-- VERIFYs): records what 99 must leave unchanged / restore. Reuses g1_pre.state() (ats_g1_pre_snapshot.sql).
--   g1_pre.snap99   fns / checks / trg / iv / vendor as g1_pre.state() returns them
--   g1_pre.priv99   every privilege on schema ats: table ACL, column ACLs, function ACL (signature-keyed)
create function g1_pre.priv() returns table (k text, acl text) language sql stable as $$
  select 'table ' || c.relname, coalesce(c.relacl::text, '') from pg_class c
   where c.relnamespace = 'ats'::regnamespace and c.relkind in ('r','v','m','p')
  union all
  select 'column ' || c.relname || '.' || a.attname, a.attacl::text from pg_attribute a join pg_class c on c.oid = a.attrelid
   where c.relnamespace = 'ats'::regnamespace and a.attnum > 0 and not a.attisdropped and a.attacl is not null
  union all
  select 'function ' || p.oid::regprocedure::text, coalesce(p.proacl::text, '') || ' owner ' || p.proowner::regrole::text
    from pg_proc p where p.pronamespace = 'ats'::regnamespace
$$;
create table g1_pre.snap99 as select * from g1_pre.state();
create table g1_pre.priv99 as select * from g1_pre.priv();
select 'g99 pre-snapshot verify OK';
