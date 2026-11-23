-- One session of a two-session race. Vars: label, uid, call (SQL text of the command), sleep (seconds before COMMIT).
\set ON_ERROR_STOP off
begin;
set local role authenticated;
select set_config('request.jwt.claim.sub', :'uid', true) as claim_sub;
select clock_timestamp() as t0 \gset
select :'label' as session, 'before call' as at, :'t0'::timestamptz as ts;
select :'label' as session, ats_ctest.try(:'call') as result;
select :'label' as session, 'after call' as at, clock_timestamp() as ts, clock_timestamp() - :'t0'::timestamptz as elapsed;
select :'label' as session, 'sleeping' as at, :sleep as seconds, pg_sleep(:sleep);
commit;
select :'label' as session, 'committed' as at, clock_timestamp() as ts;
