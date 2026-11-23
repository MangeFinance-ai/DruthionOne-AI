-- Stage 2C audit 10 -- is druthion_test reachable through the Data API?
--
-- This decides whether the open INSERT grant is a LATENT defect or a
-- BROWSER-REACHABLE one, which is the difference between "fix it in Stage 2C"
-- and "ship a lockdown this week".
--
-- PostgREST reads `pgrst.db_schemas` from a role or database setting, which
-- lands in pg_db_role_setting. That is the authoritative in-database source.
--
-- ⚠️ CROSS-CHECK THIS BY EYE as well: Supabase dashboard -> Project Settings ->
--    API -> "Exposed schemas". If the dashboard and this query disagree, trust
--    the dashboard and tell me -- it means the setting is applied somewhere
--    this query cannot see.
--
-- READ-ONLY. ONE result set.
with settings as (
  select
    coalesce(r.rolname, '<all roles>')   as applies_to_role,
    coalesce(d.datname, '<all databases>') as applies_to_database,
    unnest(s.setconfig)                  as setting
  from pg_db_role_setting s
  left join pg_roles r on r.oid = s.setrole
  left join pg_database d on d.oid = s.setdatabase
)
select
  applies_to_role,
  applies_to_database,
  setting,
  case
    when setting like 'pgrst.db_schemas=%' and setting like '%druthion_test%'
      then '⚠️ druthion_test IS EXPOSED to the Data API'
    when setting like 'pgrst.db_schemas=%'
      then 'exposed schemas listed, druthion_test NOT among them'
    else ''
  end as finding
from settings
where setting like 'pgrst.%'
   or setting like '%search_path%'
order by applies_to_role, setting;
