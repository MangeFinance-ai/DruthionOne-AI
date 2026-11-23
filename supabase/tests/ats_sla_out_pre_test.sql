-- TEST ONLY — ${DB}_g4 only, right BEFORE tests/ats_g96_pre_snapshot.sql and 96: creates real SLA state through the real
-- commands (two clocks, one paused) so that 96 has rows to refuse on and audit rows (SLA_CLOCK_*) to keep. Also records the audit rows.
-- @test sla96_pre_clocks_exist
do $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; r jsonb;
begin
  r := g1_test.run(u, $q$select ats.fn_start_sla_clock('OPENING','0000000a-0000-0000-0000-000000000010', now(), now() + interval '2 days')$q$);
  r := g1_test.run(u, $q$select ats.fn_start_sla_clock('OPENING','0000000a-0000-0000-0000-000000000210', now(), now() + interval '3 days')$q$);
  r := g1_test.run(u, format($q$select ats.fn_pause_sla_clock('%s',%s)$q$, r->'entity'->>'id', (r->'entity'->>'revision')::int));
  if (select count(*) from ats.sla_clock) <> 2 then raise exception 'expected 2 clocks'; end if;
  if (select count(*) from ats.audit_event where action like 'SLA\_CLOCK\_%') <> 3 then raise exception 'expected 3 SLA audit rows'; end if;
end $$;
select 'PASS: sla96_pre_clocks_exist';
create table g1_test.audit_snap96 as
select count(*) n, coalesce(max(id), 0) max_id, md5(string_agg(to_jsonb(e)::text, ',' order by id)) h from ats.audit_event e;
