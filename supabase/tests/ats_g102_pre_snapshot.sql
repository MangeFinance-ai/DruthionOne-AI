-- TEST ONLY — runs right before 102 on the 10x scratch databases (run_all.sh: ${DB}_g7, ${DB}_g7ro): records what 102's rollback must restore (see ats_g101_pre_snapshot.sql).
create table g1_pre.snap102 as select * from g1_pre.state();
create table g1_pre.priv102 as select * from g1_pre.priv();
create table g1_pre.extra102 as select g1_pre.idx() idx, g1_pre.sub() sub, g1_pre.rels() rels, g1_pre.cols() cols, g1_pre.fks() fks;
select 'g102 pre-snapshot verify OK';
