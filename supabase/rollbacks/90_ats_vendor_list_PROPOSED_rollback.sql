-- 90_ats_vendor_list_PROPOSED_rollback.sql
-- Inverse of 90: drops ats.fn_list_vendors(). 90 created nothing else (no table, policy, grant or CHECK change).
-- Idempotent: a re-run is a no-op.
begin;
drop function if exists ats.fn_list_vendors();
commit;
