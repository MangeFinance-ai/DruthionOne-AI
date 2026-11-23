-- TEST ONLY — 97/98 scratch databases (run_all.sh: ${DB}_g5, ${DB}_g5ro). Runs right before 97 (after 96 and
-- everything before it): records what 97's rollback must restore. Reuses g1_pre.state() (ats_g1_pre_snapshot.sql) and
-- g1_pre.priv() (ats_g99_pre_snapshot.sql), and adds:
--   g1_pre.idx()  every index in schema ats (name + definition) — 97 adds two
--   g1_pre.sub()  ats.submission: columns (type, not null, default, column ACL), constraints, table ACL — 98 adds to it
-- ats_g98_pre_snapshot.sql takes the same three snapshots right before 98.
create function g1_pre.idx() returns text language sql stable as $$
  select coalesce(string_agg(indexname || ' ' || indexdef, ' ; ' order by indexname), '') from pg_indexes where schemaname = 'ats'
$$;
create function g1_pre.sub() returns text language sql stable as $$
  select md5(
       (select string_agg(a.attname || ':' || a.atttypid::regtype::text || ':' || a.attnotnull || ':' || coalesce(pg_get_expr(d.adbin, d.adrelid), '') || ':' || coalesce(a.attacl::text, ''), ',' order by a.attname)
          from pg_attribute a left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
         where a.attrelid = 'ats.submission'::regclass and a.attnum > 0 and not a.attisdropped)
    || (select string_agg(conname || ' ' || pg_get_constraintdef(oid), ',' order by conname) from pg_constraint where conrelid = 'ats.submission'::regclass)
    || (select coalesce(relacl::text, '') from pg_class where oid = 'ats.submission'::regclass))
$$;
create table g1_pre.snap97 as select * from g1_pre.state();
create table g1_pre.priv97 as select * from g1_pre.priv();
create table g1_pre.extra97 as select g1_pre.idx() idx, g1_pre.sub() sub;
select 'g97 pre-snapshot verify OK';
