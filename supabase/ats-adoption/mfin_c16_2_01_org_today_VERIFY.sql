-- Read-only verify for mfin_c16_2_01_org_today_PROPOSED.sql. Selects only.

-- 1. The five rebuilt functions (after: 8701a512… / 31aadb83… / 47686c19… / acbb4b7c… / d45c133d…) and the helper.
select p.oid::regprocedure as fn, md5(p.prosrc) as md5, position(E'\r' in p.prosrc) > 0 as crlf,
       p.prosrc ~ '\ycurrent_date\y' as still_reads_current_date,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute
from pg_proc p
where p.oid in (to_regprocedure('mfin.fn_mfin_run_report(text,jsonb)'), to_regprocedure('mfin.fn_mfin_report_export(text,jsonb)'),
                to_regprocedure('mfin.fn_mfin_import_center_job_params(text,jsonb,bigint)'), to_regprocedure('mfin.fn_mfin_migration_start(jsonb)'),
                to_regprocedure('mfin.fn_mfin_migration_update(jsonb)'), to_regprocedure('mfin.fn_mfin_org_today(bigint)'))
order by 1;

-- 2. Each organization's time zone, whether PostgreSQL knows it, and its today next to UTC's.
--    An organization with no (or an unknown) time zone uses UTC: set one at organization setup to change that.
select o.organization_id, o.organization_code, o.time_zone,
       exists (select 1 from pg_timezone_names z where z.name = o.time_zone) as known_time_zone,
       mfin.fn_mfin_org_today(o.organization_id) as organization_today, (now() at time zone 'UTC')::date as utc_today
from admin.organization o
where exists (select 1 from mfin.accounting_book ab where ab.organization_id = o.organization_id)
order by 1;
