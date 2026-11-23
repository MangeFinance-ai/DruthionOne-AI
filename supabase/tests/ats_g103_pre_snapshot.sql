-- TEST ONLY — runs right before 103 on the 10x scratch databases (run_all.sh: ${DB}_g7, ${DB}_g7ro): records what 103's rollback must restore (see ats_g101_pre_snapshot.sql).
create table g1_pre.snap103 as select * from g1_pre.state();
create table g1_pre.priv103 as select * from g1_pre.priv();
create table g1_pre.extra103 as select g1_pre.idx() idx, g1_pre.sub() sub, g1_pre.rels() rels, g1_pre.cols() cols, g1_pre.fks() fks;
select 'g103 pre-snapshot verify OK';
