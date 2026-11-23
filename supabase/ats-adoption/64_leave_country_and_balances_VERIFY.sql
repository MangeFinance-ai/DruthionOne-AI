-- READ-ONLY VERIFY for file 64. Run AFTER applying. Reports; asserts nothing except where a result says "must be".
-- 1. The resolver is the new text (md5 of the body must be 8a50958973ed099b5e86d4634e4e1983) and nobody but the owner role can call it or the helpers (acl must not contain authenticated).
select p.oid::regprocedure::text as function, md5(p.prosrc) as md5_body, p.proacl::text as acl from pg_proc p
 where p.oid in (to_regprocedure('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)'), to_regprocedure('wfo.fn_leave_employee_country(bigint,uuid)'), to_regprocedure('wfo.fn_leave_balance_rows(bigint,integer,uuid,uuid,uuid)'));
-- 2. Which country each employee now resolves to, and from where (must show a country for every employee whose organization has one).
select e.employee_number, e.work_location_id is not null as from_location, e.legal_entity_uuid is not null as from_entity, wfo.fn_leave_employee_country(e.organization_id, e.employee_id) as country_id
  from wfo.wfo_employee e where e.employment_status in ('active', 'on_leave', 'on_notice') order by e.organization_id, e.employee_number limit 50;
-- 3. The balance function runs (empty until leave types and policies exist): rows per employee and type for each organization.
select e.organization_id, count(*) as rows from wfo.wfo_employee e cross join lateral wfo.fn_leave_balance_rows(e.organization_id, extract(year from current_date)::integer, e.employee_id) r group by 1;
-- 4. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112276000';
