-- TEST ONLY — Gate 1 scratch databases. Runs right before 90: records the state 90-93 must leave behind after
-- their rollbacks. Compared by ats_g1_rollback_test.sql.
--   fns     every function in schema ats: signature, full definition, owner, ACL
--   checks  the two ats.audit_event CHECK texts
--   trg     every non-internal trigger on ats.candidate
--   iv      ats.interview: columns, constraints, table ACL, column ACLs, policies
--   vendor  mfin.vendor table ACL (90 must grant nothing on it)
create schema g1_pre;
create function g1_pre.state() returns table (fns text, checks text, trg text, iv text, vendor text) language sql stable as $$
  select
    (select md5(string_agg(p.oid::regprocedure::text || pg_get_functiondef(p.oid) || p.proowner::regrole::text || coalesce(p.proacl::text, ''),
                           '|' order by p.oid::regprocedure::text))
       from pg_proc p where p.pronamespace = 'ats'::regnamespace and p.prokind = 'f'),
    (select string_agg(conname || ' ' || pg_get_constraintdef(oid), ' ; ' order by conname) from pg_constraint
      where conrelid = 'ats.audit_event'::regclass and conname in ('audit_event_entity_type_check', 'audit_event_action_check')),
    (select coalesce(string_agg(pg_get_triggerdef(oid), ' ; ' order by tgname), '') from pg_trigger
      where tgrelid = 'ats.candidate'::regclass and not tgisinternal),
    (select md5(
       (select string_agg(attname || ':' || atttypid::regtype::text || ':' || attnotnull || ':' || coalesce(attacl::text, ''), ',' order by attnum)
          from pg_attribute where attrelid = 'ats.interview'::regclass and attnum > 0 and not attisdropped)
       || (select string_agg(conname || ' ' || pg_get_constraintdef(oid), ',' order by conname) from pg_constraint where conrelid = 'ats.interview'::regclass)
       || (select coalesce(relacl::text, '') from pg_class where oid = 'ats.interview'::regclass)
       || (select string_agg(polname || coalesce(pg_get_expr(polqual, polrelid), ''), ',' order by polname) from pg_policy where polrelid = 'ats.interview'::regclass))),
    (select coalesce(relacl::text, '') from pg_class where oid = 'mfin.vendor'::regclass)
$$;
create table g1_pre.snap as select * from g1_pre.state();
select 'g1 pre-snapshot verify OK';
