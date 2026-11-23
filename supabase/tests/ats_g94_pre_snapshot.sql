-- TEST ONLY — 94 scratch databases (run_all.sh: ${DB}_g2, ${DB}_g2ro). Runs right before 94 (after 90-93, 99 and their
-- tests/VERIFYs): records what 94 must leave unchanged / restore. Reuses g1_pre.state() / g1_pre.priv()
-- (ats_g1_pre_snapshot.sql, ats_g99_pre_snapshot.sql).
create table g1_pre.snap94 as select * from g1_pre.state();
create table g1_pre.priv94 as select * from g1_pre.priv();
select 'g94 pre-snapshot verify OK';
