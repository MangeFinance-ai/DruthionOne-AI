-- TEST ONLY — ${DB}_g4, right after the REFUSED run of 96 (no confirmation given): nothing at all changed.
-- @test sla96_refused_without_confirmation_changes_nothing
do $$
begin
  if (select count(*) from ats.sla_clock) <> 2 then raise exception 'rows were deleted by a refused run'; end if;
  if (select count(*) from pg_proc where pronamespace = 'ats'::regnamespace and proname ~* 'sla') <> 8 then raise exception 'an SLA function was dropped by a refused run'; end if;
  if (select fns from g1_pre.state()) is distinct from (select fns from g1_pre.snap96)
     or (select checks from g1_pre.state()) is distinct from (select checks from g1_pre.snap96)
     or g1_pre.sla_state() is distinct from (select s from g1_pre.sla96) then
    raise exception 'state differs from the pre-96 snapshot after a refused run';
  end if;
end $$;
select 'PASS: sla96_refused_without_confirmation_changes_nothing';
