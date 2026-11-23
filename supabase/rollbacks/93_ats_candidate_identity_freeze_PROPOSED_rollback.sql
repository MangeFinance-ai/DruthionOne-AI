-- 93_ats_candidate_identity_freeze_PROPOSED_rollback.sql
-- Inverse of 93: drops the trigger candidate_identity_freeze on ats.candidate and its function. 93 created nothing
-- else. After this, the four identity fields are editable again for every candidate (the core candidate_update
-- policy is the only gate). No data is changed. Idempotent: a re-run is a no-op.
begin;
drop trigger if exists candidate_identity_freeze on ats.candidate;
drop function if exists ats.tg_candidate_identity_freeze();
commit;
