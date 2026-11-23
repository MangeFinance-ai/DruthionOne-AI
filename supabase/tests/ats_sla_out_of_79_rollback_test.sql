-- TEST ONLY — right after rollbacks/96_..._rollback.sql on the 96 scratch DBs: ats.sla_clock is back (EMPTY), every ats function
-- equals its pre-96 definition, owner and ACL, every privilege equals the pre-96 dump, the table's structure/policies/ACL equal
-- the snapshot, and the audit CHECKs equal the snapshot (the widened 94 text).
-- @test rollback96_state_equals_pre
do $$
begin
  if to_regclass('ats.sla_clock') is null then raise exception 'sla_clock not recreated'; end if;
  if (select count(*) from ats.sla_clock) <> 0 then raise exception 'recreated sla_clock is not empty'; end if;
  if (select fns from g1_pre.state()) is distinct from (select fns from g1_pre.snap96) then raise exception 'ats functions differ from pre-96'; end if;
  if (select checks from g1_pre.state()) is distinct from (select checks from g1_pre.snap96) then raise exception 'audit CHECKs differ from pre-96'; end if;
  if exists (select 1 from g1_pre.priv() a full join g1_pre.priv96 b on a.k = b.k where a.acl is distinct from b.acl) then raise exception 'privileges differ from pre-96'; end if;
  if g1_pre.sla_state() is distinct from (select s from g1_pre.sla96) then raise exception 'sla_clock structure differs from pre-96'; end if;
end $$;
select 'PASS: rollback96_state_equals_pre';
