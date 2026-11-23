-- READ-ONLY. Is P11c / P12 live, and are they recorded? Run before mfin_migration_record_p11c_p12_PROPOSED.sql and after.
select v.version, v.name,
       exists (select 1 from supabase_migrations.schema_migrations m where m.version = v.version and m.name = v.name) as recorded,
       case v.version
         when '20261027100000' then (select md5(prosrc) from pg_proc where oid = 'mfin.fn_mfin_run_report(text,jsonb)'::regprocedure) = '3c8be2e0ee1696e8e5e3fa81d942e4ae'
         else (select md5(prosrc) from pg_proc where oid = 'mfin.fn_mfin_list_collections(jsonb)'::regprocedure) in ('7f47244e92224c95083aae42e36a54ed', '6a5b6fb6ac692e604082e839f0279a48')
          and (select md5(prosrc) from pg_proc where oid = 'mfin.fn_mfin_collections_summary(jsonb)'::regprocedure) in ('88c93f6d333befbf9b4c80869dc91fa6', 'cc5c198e4dcf2b18a2e1ffa59512a567')
       end as live,
       (select max(version) from supabase_migrations.schema_migrations) as latest_recorded
from (values ('20261027100000', 'mfin_p11c_ageing_posted_and_unapplied'),
             ('20261027100100', 'mfin_p12_collections_posted_and_unapplied')) v(version, name)
order by 1;
