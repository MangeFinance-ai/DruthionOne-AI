-- TEST ONLY — runs right after rollbacks/101_..._rollback.sql on the 10x scratch databases: ats.company and fn_set_primary_contact are gone, the five foreign keys point at mfin.vendor again, and every ats function, CHECK, privilege, index, relation, column shape and foreign key equals the
-- pre-101 snapshot (g1_pre.snap101 / priv101 / extra101, ats_g101_pre_snapshot.sql).

-- @test rollback101_state_equals_pre
do $$
begin
  if to_regclass('ats.company') is not null or to_regprocedure('ats.fn_set_primary_contact(uuid,integer)') is not null then raise exception 'a 101 object is left'; end if;
  if (select fns from g1_pre.state()) is distinct from (select fns from g1_pre.snap101) then raise exception 'ats functions differ from pre-101'; end if;
  if (select checks from g1_pre.state()) is distinct from (select checks from g1_pre.snap101) then raise exception 'audit CHECKs differ from pre-101'; end if;
  if exists (select 1 from g1_pre.priv() a full join g1_pre.priv101 b on a.k = b.k where a.acl is distinct from b.acl) then raise exception 'privileges differ from pre-101'; end if;
  if (g1_pre.idx(), g1_pre.sub(), g1_pre.rels(), g1_pre.cols(), g1_pre.fks()) is distinct from (select (idx, sub, rels, cols, fks) from g1_pre.extra101) then raise exception 'indexes, relations, columns or foreign keys differ from pre-101'; end if;
end $$;
select 'PASS: rollback101_state_equals_pre';
