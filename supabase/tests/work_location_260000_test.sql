-- Druthion One -- verification suite for migration 20260930260000 (structured work location; legacy text retired).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only syntax-checked (pglast).
--    Steps marked "REHEARSAL:" are guesses about live data (which organizations, legal entities and geography rows exist)
--    that the first run will confirm or correct. A failing check is a finding to triage, not necessarily a defect in the
--    migration -- but NONE may be deleted to make a run green.
--
-- WHERE TO RUN: the RESTORED COPY of live DruthionOne used for the rehearsal, AFTER 230000, 240000, 250000 and
-- 260000 have been applied to it. Never against production. It writes real rows and ROLLS EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/work_location_260000_test.sql      (through the reh() guard)
--
-- WHAT IS NOT HERE, and where it is covered: the positive path of wfo.fn_work_locations() needs a signed-in login holding
-- WFO_HR_EMPLOYEE READ with an ACTIVE organization -- seeded state this file does not build. It is exercised end to end by
-- flow F6c (browser or curl). This file proves the negative paths (fails closed) and everything the triggers guarantee.
--
-- ORDER IN THE REHEARSAL: run onboarding_provisioning_test.sql (the 86 checks) AFTER 260000 is applied as well. It creates
-- employees through fn_provision_employee / fn_complete_organization_setup with NO location; any failure there is a
-- regression introduced by 260000.

begin;

create temporary table _t   (name text, passed boolean, detail text) on commit drop;
create temporary table _ctx (k text primary key, v text)            on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;
create function pg_temp.cx(p_k text) returns text language sql as $$ select v from _ctx where k = p_k $$;

-- Runs one statement and reports the SQLSTATE it raised ('' when it succeeded).
create function pg_temp.state_of(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return '';
exception when others then
  return sqlstate;
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. CATALOG: what the migration created, and that it created nothing it should not have
-- ════════════════════════════════════════════════════════════════════════════
select pg_temp.chk('1.1 wfo_employee.work_location_id exists, is uuid and NULLABLE',
  exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee'
            and column_name = 'work_location_id' and data_type = 'uuid' and is_nullable = 'YES'));

select pg_temp.chk('1.2 it references admin.organization_location(id) ON DELETE RESTRICT',
  exists (select 1 from pg_constraint c
            where c.conrelid = 'wfo.wfo_employee'::regclass and c.contype = 'f'
              and c.confrelid = 'admin.organization_location'::regclass and c.confdeltype = 'r'
              and c.conkey = array[(select attnum from pg_attribute where attrelid = 'wfo.wfo_employee'::regclass and attname = 'work_location_id')]));

select pg_temp.chk('1.3 the partial index exists',
  to_regclass('wfo.ix_wfo_employee_work_location') is not null);

select pg_temp.chk('1.4 the integrity trigger exists, is enabled, and fires on work_location_id, work_location AND organization_id',
  exists (select 1 from pg_trigger t
            where t.tgrelid = 'wfo.wfo_employee'::regclass and t.tgname = 'wfo_employee_validate_work_location'
              and not t.tgisinternal and t.tgenabled = 'O'
              and (t.tgtype & 4) = 4 and (t.tgtype & 16) = 16                                   -- INSERT and UPDATE
              and (select array_agg(a.attname::text order by a.attname) from pg_attribute a
                    where a.attrelid = t.tgrelid and a.attnum = any (t.tgattr)) = array['organization_id', 'work_location', 'work_location_id']));

select pg_temp.chk('1.5 the legacy free-text column still exists (historical display data)',
  exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'work_location'));

select pg_temp.chk('1.6 the trigger function and fn_work_locations are SECURITY DEFINER with a pinned search_path',
  (select bool_and(p.prosecdef and p.proconfig is not null and exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%'))
     from pg_proc p where p.oid in ('wfo.fn_wfo_employee_validate_work_location()'::regprocedure, 'wfo.fn_work_locations()'::regprocedure)));

select pg_temp.chk('1.7 fn_work_locations: authenticated CAN execute; anon and service_role CANNOT',
  has_function_privilege('authenticated', 'wfo.fn_work_locations()', 'EXECUTE')
  and not has_function_privilege('anon', 'wfo.fn_work_locations()', 'EXECUTE')
  and not has_function_privilege('service_role', 'wfo.fn_work_locations()', 'EXECUTE'));

select pg_temp.chk('1.8 the trigger function and fn_create_employee_record are internal: no anon, authenticated or service_role',
  not exists (select 1 from (values ('wfo.fn_wfo_employee_validate_work_location()'), ('wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)')) f(fn),
                            (values ('anon'), ('authenticated'), ('service_role')) r(role)
              where has_function_privilege(r.role, f.fn::regprocedure, 'EXECUTE')));

select pg_temp.chk('1.9 fn_create_employee_record no longer writes the legacy column, and does write work_location_id',
  (select p.prosrc !~ 'hire_date,\s*work_location\s*[,)]' and p.prosrc ~ 'work_location_id'
     from pg_proc p where p.oid = 'wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)'::regprocedure));

select pg_temp.chk('1.10 organization_location policies are UNCHANGED: still four, all gated on MFIN_ADM_LOCATION, none mentioning WFO',
  (select count(*) = 4 and bool_and(coalesce(qual, with_check) like '%MFIN_ADM_LOCATION%' and coalesce(qual, with_check) not like '%WFO%')
     from pg_policies where schemaname = 'admin' and tablename = 'organization_location'));

-- ════════════════════════════════════════════════════════════════════════════
-- 2. SEED (as postgres; rolled back)
-- ════════════════════════════════════════════════════════════════════════════
-- REHEARSAL: two existing organizations, one existing legal entity (organization_location.legal_entity_id is NOT NULL and
-- a foreign key to mfin.legal_entity; live had 5 rows on 2026-09-25), and one existing city/state/country combination.
insert into _ctx select 'orgA', organization_id::text from admin.organization order by organization_id limit 1;
insert into _ctx select 'orgB', organization_id::text from admin.organization order by organization_id offset 1 limit 1;
insert into _ctx select 'legal', id::text from mfin.legal_entity order by id limit 1;
insert into _ctx select 'city', city_id::text from admin.city order by city_id limit 1;
insert into _ctx select 'state', state_id::text from admin.city order by city_id limit 1;          -- CONFIRMED live 2026-09-27: city carries state_id
insert into _ctx select 'country', s.country_id::text from admin.city c join admin.state s on s.state_id = c.state_id
  where c.city_id = pg_temp.cx('city')::bigint;      -- CONFIRMED live 2026-09-27: country_id is on admin.state, not admin.city; join through the same city picked above

select pg_temp.chk('2.0 seed found two organizations, a legal entity and a geography row',
  (select count(*) from _ctx where k in ('orgA', 'orgB', 'legal', 'city', 'state', 'country')) = 6,
  (select string_agg(k, ',') from _ctx));

create function pg_temp.mkloc(p_org bigint, p_code text, p_status text) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  -- REHEARSAL: the NOT NULL list is the one read from live on 2026-09-25 (no CHECK constraints on type/status).
  insert into admin.organization_location (id, organization_id, legal_entity_id, location_code, location_name, location_type,
                                           country_id, state_id, city_id, address_line1, status, created_by, updated_by)
  values (v, p_org, pg_temp.cx('legal')::uuid, p_code, 'Test ' || p_code, 'OFFICE',
          pg_temp.cx('country')::bigint, pg_temp.cx('state')::bigint, pg_temp.cx('city')::bigint, '1 Test Street', p_status,
          gen_random_uuid(), gen_random_uuid());
  return v;
end $$;

insert into _ctx values ('locA',    pg_temp.mkloc(pg_temp.cx('orgA')::bigint, 'ZZA1', 'ACTIVE')::text);
insert into _ctx values ('locA_off', pg_temp.mkloc(pg_temp.cx('orgA')::bigint, 'ZZA2', 'INACTIVE')::text);
insert into _ctx values ('locB',    pg_temp.mkloc(pg_temp.cx('orgB')::bigint, 'ZZB1', 'ACTIVE')::text);

create function pg_temp.emp(p_org bigint, p_extra jsonb) returns uuid language sql as $$
  select wfo.fn_create_employee_record(p_org, null, null,
    jsonb_build_object('first_name', 'Zed', 'last_name', 'Test', 'work_email', 'zz-' || gen_random_uuid() || '@loc.test', 'hire_date', '2026-10-01') || p_extra)
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. CREATE PATH (wfo.fn_create_employee_record -- what both provisioning workflows call)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  a bigint := pg_temp.cx('orgA')::bigint;
  v uuid;
  v36 uuid;
  v37 uuid;
begin
  v := pg_temp.emp(a, jsonb_build_object('work_location_id', pg_temp.cx('locA')));
  perform pg_temp.chk('3.1 an employee is created with an ACTIVE location of ITS OWN organization; the legacy text stays NULL',
    (select work_location_id::text = pg_temp.cx('locA') and work_location is null from wfo.wfo_employee where employee_id = v));

  perform pg_temp.chk('3.2 ANOTHER organization''s location is refused (23514)',
    pg_temp.state_of(format($q$select pg_temp.emp(%s, jsonb_build_object('work_location_id', %L))$q$, a, pg_temp.cx('locB'))) = '23514');

  perform pg_temp.chk('3.3 an INACTIVE location is refused (23514)',
    pg_temp.state_of(format($q$select pg_temp.emp(%s, jsonb_build_object('work_location_id', %L))$q$, a, pg_temp.cx('locA_off'))) = '23514');

  perform pg_temp.chk('3.4 a location id that does not exist is refused (FK 23503, or the trigger 23514)',
    pg_temp.state_of(format($q$select pg_temp.emp(%s, jsonb_build_object('work_location_id', %L))$q$, a, gen_random_uuid())) in ('23503', '23514'));

  perform pg_temp.chk('3.5 the LEGACY text in the payload is refused, not silently dropped (23514)',
    pg_temp.state_of(format($q$select pg_temp.emp(%s, jsonb_build_object('work_location', 'HQ'))$q$, a)) = '23514');

  -- Bind the created id to a variable FIRST, then filter by it -- exactly like v above. Calling pg_temp.emp() (which INSERTs) inline
  -- inside a `column = pg_temp.emp(...)` WHERE-clause predicate, as this check originally did, does not guarantee the function runs
  -- exactly once: the row it creates and the row the outer SELECT ends up filtering for are not guaranteed to be the one same call.
  v36 := pg_temp.emp(a, jsonb_build_object('work_location', '   '));
  perform pg_temp.chk('3.6 a blank legacy value counts as absent: the employee is created with no location at all',
    (select work_location_id is null and work_location is null from wfo.wfo_employee where employee_id = v36));

  v37 := pg_temp.emp(a, '{}'::jsonb);
  perform pg_temp.chk('3.7 no location at all is fine -- a new organization owns none',
    (select work_location_id is null and work_location is null from wfo.wfo_employee where employee_id = v37));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. UPDATE PATH (the trigger guards EVERY writer, not just the workflows)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  a bigint := pg_temp.cx('orgA')::bigint;
  b bigint := pg_temp.cx('orgB')::bigint;
  v uuid := pg_temp.emp(a, '{}'::jsonb);
  legacy uuid := pg_temp.emp(a, '{}'::jsonb);
begin
  perform pg_temp.chk('4.1 assigning an active same-organization location succeeds',
    pg_temp.state_of(format('update wfo.wfo_employee set work_location_id = %L where employee_id = %L', pg_temp.cx('locA'), v)) = '');
  perform pg_temp.chk('4.2 assigning another organization''s location is refused (23514)',
    pg_temp.state_of(format('update wfo.wfo_employee set work_location_id = %L where employee_id = %L', pg_temp.cx('locB'), v)) = '23514');
  perform pg_temp.chk('4.3 assigning an inactive location is refused (23514)',
    pg_temp.state_of(format('update wfo.wfo_employee set work_location_id = %L where employee_id = %L', pg_temp.cx('locA_off'), v)) = '23514');
  -- REHEARSAL: another trigger may refuse an organization change first, with a different SQLSTATE; if so 4.4 needs that state, not a deletion.
  perform pg_temp.chk('4.4 MOVING an employee to another organization while they keep this location is refused (23514)',
    pg_temp.state_of(format('update wfo.wfo_employee set organization_id = %s where employee_id = %L', b, v)) = '23514');
  perform pg_temp.chk('4.5 clearing the location succeeds',
    pg_temp.state_of(format('update wfo.wfo_employee set work_location_id = null where employee_id = %L', v)) = '');
  perform pg_temp.chk('4.6 SETTING the legacy text on an employee is refused (23514)',
    pg_temp.state_of(format($q$update wfo.wfo_employee set work_location = 'HQ' where employee_id = %L$q$, v)) = '23514');

  -- Simulate a row that PREDATES the migration: legacy text present. The trigger must be off only for this one setup step.
  execute 'alter table wfo.wfo_employee disable trigger wfo_employee_validate_work_location';
  update wfo.wfo_employee set work_location = 'Old HQ' where employee_id = legacy;
  execute 'alter table wfo.wfo_employee enable trigger wfo_employee_validate_work_location';

  perform pg_temp.chk('4.7 an old row whose legacy text is untouched can still be edited (other columns)',
    pg_temp.state_of(format($q$update wfo.wfo_employee set first_name = 'Renamed' where employee_id = %L$q$, legacy)) = ''
    and (select work_location from wfo.wfo_employee where employee_id = legacy) = 'Old HQ');
  perform pg_temp.chk('4.8 re-saving the SAME legacy value is not a change',
    pg_temp.state_of(format($q$update wfo.wfo_employee set work_location = 'Old HQ' where employee_id = %L$q$, legacy)) = '');
  perform pg_temp.chk('4.9 CHANGING the legacy value is refused (23514)',
    pg_temp.state_of(format($q$update wfo.wfo_employee set work_location = 'Elsewhere' where employee_id = %L$q$, legacy)) = '23514');
  declare v_st text := pg_temp.state_of(format('update wfo.wfo_employee set work_location = null where employee_id = %L', legacy));
  begin
    perform pg_temp.chk('4.10 CLEARING the legacy value succeeds -- history can be retired',
      v_st = '' and (select work_location from wfo.wfo_employee where employee_id = legacy) is null,
      format('state_of=%L, work_location now=%L', v_st, (select work_location from wfo.wfo_employee where employee_id = legacy)));
  end;
  perform pg_temp.chk('4.11 an old row can be given a structured location while its legacy text is still present',
    (select pg_temp.state_of(format('update wfo.wfo_employee set work_location_id = %L where employee_id = %L', pg_temp.cx('locA'), legacy))) = '');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 5. RESTRICT: a location that is in use cannot be deleted out from under an employee
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  a bigint := pg_temp.cx('orgA')::bigint;
  loc uuid := pg_temp.mkloc(a, 'ZZA9', 'ACTIVE');
begin
  perform pg_temp.emp(a, jsonb_build_object('work_location_id', loc));
  perform pg_temp.chk('5.1 deleting a location that an employee uses is refused (23503, ON DELETE RESTRICT)',
    pg_temp.state_of(format('delete from admin.organization_location where id = %L', loc)) = '23503');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 6. fn_work_locations FAILS CLOSED (the positive path is flow F6c)
-- ════════════════════════════════════════════════════════════════════════════
-- Same shape as pg_temp.run() in onboarding_provisioning_test.sql: the role and JWT claims are set INSIDE the function
-- (which runs as postgres), so nothing here depends on the temp schema being reachable by the simulated role.
create function pg_temp.state_as(p_sub text, p_role text, p_sql text) returns text language plpgsql as $$
begin
  perform set_config('request.jwt.claims', case when p_sub is null then '' else json_build_object('sub', p_sub, 'role', 'authenticated')::text end, true);
  perform set_config('role', p_role, true);
  execute p_sql;
  perform set_config('role', 'none', true);
  return '';
exception when others then
  perform set_config('role', 'none', true);
  return sqlstate;
end $$;

select pg_temp.chk('6.1 with no signed-in user it raises 42501 -- it neither returns rows nor an empty result',
  pg_temp.state_as(null, 'authenticated', 'select * from wfo.fn_work_locations()') = '42501');

select pg_temp.chk('6.2 a signed-in login that holds nothing (no membership, no role, no active organization) is refused (42501)',
  pg_temp.state_as(gen_random_uuid()::text, 'authenticated', 'select * from wfo.fn_work_locations()') = '42501');

select pg_temp.chk('6.3 anon cannot call it at all (permission denied, 42501)',
  pg_temp.state_as(null, 'anon', 'select * from wfo.fn_work_locations()') = '42501');

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
