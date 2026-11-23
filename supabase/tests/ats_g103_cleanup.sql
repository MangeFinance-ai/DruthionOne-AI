-- TEST ONLY — ${DB}_g7: removes the interviews that have no application so 103's rollback can run (it refuses while they exist). Run as postgres, after the REFUSE check.
-- a submitted scorecard is immutable by trigger; the test harness (superuser) steps around that for clean-up only
set session_replication_role = replica;
delete from ats.interview_scorecard where interview_id in (select id from ats.interview where application_id is null);
delete from ats.interview_panelist where interview_id in (select id from ats.interview where application_id is null);
delete from ats.interview where application_id is null;
reset session_replication_role;
select 'g103 cleanup OK';
