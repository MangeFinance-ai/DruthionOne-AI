-- Read-only verify for mfin_c16_3_01_migration_run_commit_lock_PROPOSED.sql. Selects only.

-- 1. The trigger function (expect md5 19885dc8f99658fa51524c6a638682bb after applying, 41cfc02e2fe07ece7fc9042b192b430f
--    before; takes_migration_lock true after; authenticated_can_execute false).
select p.oid::regprocedure as fn, md5(p.prosrc) as md5, p.prosecdef as security_definer,
       position('hashtextextended(''mfin.migration_run:'' || new.organization_id, 0)' in p.prosrc) > 0 as takes_migration_lock,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute
from pg_proc p where p.oid = to_regprocedure('mfin.fn_mfin_guard_migration_lock()');

-- 2. Its three triggers (expect three, unchanged by C16-3).
select tgrelid::regclass as on_table, tgname, pg_get_triggerdef(oid) as definition
from pg_trigger where not tgisinternal and tgfoid = to_regprocedure('mfin.fn_mfin_guard_migration_lock()') order by 1, 2;

-- 3. The lock it shares: sign-off and reopen take the same key (expect two rows, shares_lock true).
select p.oid::regprocedure as fn, position('hashtextextended(''mfin.migration_run:'' || v_org, 0)' in p.prosrc) > 0 as shares_lock
from pg_proc p where p.oid in (to_regprocedure('mfin.fn_mfin_migration_complete(jsonb)'), to_regprocedure('mfin.fn_mfin_migration_reopen(jsonb)'))
order by 1;

-- 4. What the race (order B) could already have left (expect none): a COMPLETED run holding an opening import committed after
--    its sign-off. Both timestamps are now() — transaction START — so order A (commit started first) does not show here.
select r.organization_id, r.id as run_id, r.completed_at, j.id as job_id, j.import_type, j.committed_at
from mfin.migration_run r join mfin.import_stage_job j on j.migration_run_id = r.id
where r.status = 'COMPLETED' and j.status = 'COMMITTED' and j.import_type in ('opening-tb', 'open-ar', 'open-ap')
  and j.committed_at > r.completed_at
order by 1, 3;
