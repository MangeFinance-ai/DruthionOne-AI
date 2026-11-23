-- TEST ONLY — 97/98 scratch databases (run_all.sh: ${DB}_g5, ${DB}_g5ro). Runs right after 97 + its VERIFY and right
-- before 98: records what 98's rollback must restore. Helpers come from ats_g97_pre_snapshot.sql.
create table g1_pre.snap98 as select * from g1_pre.state();
create table g1_pre.priv98 as select * from g1_pre.priv();
create table g1_pre.extra98 as select g1_pre.idx() idx, g1_pre.sub() sub;
select 'g98 pre-snapshot verify OK';
