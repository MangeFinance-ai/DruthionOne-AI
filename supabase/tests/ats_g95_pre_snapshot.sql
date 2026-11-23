-- TEST ONLY — 95 scratch databases (run_all.sh: ${DB}_g3, ${DB}_g3ro). Runs right before 95 (after the storage stub): records what
-- 95 must leave unchanged / restore: every ats function / table / column privilege (g1_pre.priv), the ats function set (g1_pre.state),
-- and storage.buckets / storage.objects policy + bucket state.
create function g1_pre.storage_state() returns text language sql stable as $$
  select coalesce((select string_agg(to_jsonb(b)::text, ',' order by id) from storage.buckets b), '')
      || '|' || coalesce((select string_agg(policyname || cmd || coalesce(qual, '') || coalesce(with_check, ''), ',' order by policyname)
                            from pg_policies where schemaname = 'storage' and tablename = 'objects'), '')
$$;
create table g1_pre.snap95 as select * from g1_pre.state();
create table g1_pre.priv95 as select * from g1_pre.priv();
create table g1_pre.storage95 as select g1_pre.storage_state() s;
select 'g95 pre-snapshot verify OK';
