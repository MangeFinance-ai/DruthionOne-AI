-- TEST ONLY — 96 scratch databases (run_all.sh: ${DB}_g4, ${DB}_g4ro). Runs right before 96 (after 94 and everything before):
-- records what 96's rollback must restore. g1_pre.state() already holds every ats function (md5 of definition+owner+ACL) and the
-- two audit CHECK texts; this adds the table side of ats.sla_clock (columns, constraints, indexes, policies, ACLs) and its ACL dump.
create function g1_pre.sla_state() returns text language plpgsql stable as $$
declare r text;
begin
  if to_regclass('ats.sla_clock') is null then return 'NO TABLE'; end if;
  select md5(
       (select string_agg(a.attname || ':' || a.atttypid::regtype::text || ':' || a.attnotnull || ':' || coalesce(pg_get_expr(d.adbin, d.adrelid), '') || ':' || coalesce(a.attacl::text, ''), ',' order by a.attnum)
          from pg_attribute a left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum where a.attrelid = 'ats.sla_clock'::regclass and a.attnum > 0 and not a.attisdropped)
    || (select string_agg(conname || ' ' || pg_get_constraintdef(oid), ',' order by conname) from pg_constraint where conrelid = 'ats.sla_clock'::regclass)
    || (select string_agg(indexdef, ',' order by indexname) from pg_indexes where schemaname = 'ats' and tablename = 'sla_clock')
    || (select coalesce(string_agg(polname || polcmd::text || polpermissive::text || coalesce(pg_get_expr(polqual, polrelid), '') || coalesce(pg_get_expr(polwithcheck, polrelid), ''), ',' order by polname), '') from pg_policy where polrelid = 'ats.sla_clock'::regclass)
    || (select coalesce(relacl::text, '') || relrowsecurity::text || relforcerowsecurity::text from pg_class where oid = 'ats.sla_clock'::regclass)) into r;
  return r;
end $$;
create table g1_pre.snap96 as select * from g1_pre.state();
create table g1_pre.priv96 as select * from g1_pre.priv();
create table g1_pre.sla96 as select g1_pre.sla_state() s;
select 'g96 pre-snapshot verify OK';
