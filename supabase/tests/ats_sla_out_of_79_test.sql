-- TEST ONLY — 96 scratch databases (run_all.sh: ${DB}_g4, ${DB}_g4ro), right AFTER 96_ats_sla_out_of_79_PROPOSED.sql. STUB helpers.
-- ${DB}_g4 holds SLA data (tests/ats_sla_out_pre_test.sql ran before 96 and 96 was applied with the explicit confirmation):
--   the clocks are gone with the table, the audit rows are untouched, the audit CHECKs stay widened.
-- ${DB}_g4ro holds none: the audit CHECKs are narrowed to the exact 96 text.

-- @test sla96_objects_gone_others_intact
do $$
begin
  if exists (select 1 from pg_proc where pronamespace = 'ats'::regnamespace and proname ~* 'sla') then raise exception 'SLA function left'; end if;
  if to_regclass('ats.sla_clock') is not null then raise exception 'sla_clock left'; end if;
  -- every non-SLA function equals its pre-96 definition (the snapshot hashes ALL functions, so compare after removing the SLA ones)
  if (select md5(string_agg(p.oid::regprocedure::text || pg_get_functiondef(p.oid) || p.proowner::regrole::text || coalesce(p.proacl::text, ''), '|' order by p.oid::regprocedure::text))
        from pg_proc p where p.pronamespace = 'ats'::regnamespace and p.prokind = 'f')
     is not distinct from (select fns from g1_pre.snap96) then raise exception 'functions unchanged: 96 removed nothing'; end if;
  if (select count(*) from g1_pre.priv() a full join g1_pre.priv96 b on a.k = b.k
       where a.acl is distinct from b.acl and coalesce(a.k, b.k) !~* 'sla') <> 0 then
    raise exception 'a non-SLA privilege changed';
  end if;
end $$;
select 'PASS: sla96_objects_gone_others_intact';

-- @test sla96_other_79_commands_still_work
-- The non-SLA 79 commands run as before (a new DRAFT assessment is created through the real command).
do $$
declare r jsonb;
begin
  r := g1_test.run('aaaaaaaa-0000-0000-0000-000000000001',
        $q$select ats.fn_create_assessment('0000000a-0000-0000-0000-000000000262','QUESTION_SET','After 96','Still works',30)$q$);
  if r->'entity'->>'status' <> 'DRAFT' then raise exception 'assessment: %', r; end if;
end $$;
select 'PASS: sla96_other_79_commands_still_work';

-- @test sla96_audit_checks_and_rows
do $$
declare
  v_rows bigint := (select count(*) from ats.audit_event where entity_type = 'SLA_CLOCK' or action like 'SLA\_CLOCK\_%');
  v_snap record;
begin
  if v_rows > 0 then
    if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check') not like '%''SLA_CLOCK_STARTED''::text%' then
      raise exception 'SLA audit rows exist but the action CHECK was narrowed';
    end if;
    select * into v_snap from g1_test.audit_snap96;
    -- every audit row that existed before 96 is byte-identical (the one assessment above added a row after the snapshot)
    if (select md5(string_agg(to_jsonb(e)::text, ',' order by id)) from ats.audit_event e where id <= v_snap.max_id) is distinct from v_snap.h
       or (select count(*) from ats.audit_event where id <= v_snap.max_id) <> v_snap.n then
      raise exception 'audit rows changed by 96';
    end if;
  elsif (select checks from g1_pre.state()) is not distinct from (select checks from g1_pre.snap96) then
    raise exception 'no SLA audit rows but the CHECKs were not narrowed';
  end if;
end $$;
select 'PASS: sla96_audit_checks_and_rows';
