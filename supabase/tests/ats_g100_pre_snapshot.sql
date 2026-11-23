-- TEST ONLY — 100 scratch databases (run_all.sh: ${DB}_g6, ${DB}_g6ro). Runs right before 100 (after 98): records what 100's rollback must
-- restore. Reuses g1_pre.state() / priv() / idx() / sub() (ats_g1, ats_g99, ats_g97 snapshots) and adds the list of every relation in `ats`.
create function g1_pre.rels() returns text language sql stable as $$
  select coalesce(string_agg(relname || ':' || relkind::text, ',' order by relname), '') from pg_class where relnamespace = 'ats'::regnamespace and relkind in ('r','v','m','p','S')
$$;
create table g1_pre.snap100 as select * from g1_pre.state();
create table g1_pre.priv100 as select * from g1_pre.priv();
create table g1_pre.extra100 as select g1_pre.idx() idx, g1_pre.sub() sub, g1_pre.rels() rels;
select 'g100 pre-snapshot verify OK';
