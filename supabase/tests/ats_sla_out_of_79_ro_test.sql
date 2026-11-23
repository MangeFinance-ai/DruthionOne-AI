-- TEST ONLY — ${DB}_g4ro (no SLA data, no g1_test helpers), right AFTER 96: the SLA objects are gone, the audit CHECKs are narrowed to
-- the exact 96 text (no audit row uses an SLA value), and every non-SLA privilege equals the pre-96 dump.
-- @test sla96ro_gone_and_checks_narrowed
do $$
declare v_et text; v_ac text;
begin
  if exists (select 1 from pg_proc where pronamespace = 'ats'::regnamespace and proname ~* 'sla') then raise exception 'SLA function left'; end if;
  if to_regclass('ats.sla_clock') is not null then raise exception 'sla_clock left'; end if;
  if (select fns from g1_pre.state()) is not distinct from (select fns from g1_pre.snap96) then raise exception '96 removed no function'; end if;
  if exists (select 1 from g1_pre.priv() a full join g1_pre.priv96 b on a.k = b.k where a.acl is distinct from b.acl and coalesce(a.k, b.k) !~* 'sla') then
    raise exception 'a non-SLA privilege changed';
  end if;
  select pg_get_constraintdef(oid) into v_et from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_ac from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  if v_et like '%SLA_CLOCK%' or v_ac like '%SLA_CLOCK%' then raise exception 'an SLA value is still in a CHECK'; end if;
  if (select checks from g1_pre.state()) is not distinct from (select checks from g1_pre.snap96) then raise exception 'CHECKs were not narrowed'; end if;
end $$;
select 'PASS: sla96ro_gone_and_checks_narrowed';
