-- TEST ONLY — runs right after rollbacks/102_..._rollback.sql on the 10x scratch databases: ats.org_setting, ats.org_setting_event, fn_set_rtr_policy and fn_rtr_required are gone, both commands have their old text, and every ats function, CHECK, privilege, index, relation, column shape and foreign key equals the
-- pre-102 snapshot (g1_pre.snap102 / priv102 / extra102, ats_g102_pre_snapshot.sql).

-- @test rollback102_state_equals_pre
do $$
begin
  if to_regclass('ats.org_setting') is not null or to_regclass('ats.org_setting_event') is not null or to_regprocedure('ats.fn_set_rtr_policy(boolean)') is not null or to_regprocedure('ats.fn_rtr_required(bigint)') is not null then raise exception 'a 102 object is left'; end if;
  if (select fns from g1_pre.state()) is distinct from (select fns from g1_pre.snap102) then raise exception 'ats functions differ from pre-102'; end if;
  if (select checks from g1_pre.state()) is distinct from (select checks from g1_pre.snap102) then raise exception 'audit CHECKs differ from pre-102'; end if;
  if exists (select 1 from g1_pre.priv() a full join g1_pre.priv102 b on a.k = b.k where a.acl is distinct from b.acl) then raise exception 'privileges differ from pre-102'; end if;
  if (g1_pre.idx(), g1_pre.sub(), g1_pre.rels(), g1_pre.cols(), g1_pre.fks()) is distinct from (select (idx, sub, rels, cols, fks) from g1_pre.extra102) then raise exception 'indexes, relations, columns or foreign keys differ from pre-102'; end if;
end $$;
select 'PASS: rollback102_state_equals_pre';
