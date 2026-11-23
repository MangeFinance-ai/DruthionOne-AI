-- Regression test for migration preflight function-existence checks.
-- A function signature is not a relation name: use to_regprocedure, not to_regclass.
begin;

create temporary table _signature_lookup_test (name text, passed boolean) on commit drop;

create function pg_temp.signature_lookup_probe(p_id uuid, p_value jsonb, p_org bigint, p_emp uuid)
returns boolean language sql immutable as $$ select true $$;

insert into _signature_lookup_test values
  ('to_regclass does not resolve a function signature',
   to_regclass('pg_temp.signature_lookup_probe(uuid,jsonb,bigint,uuid)') is null),
  ('to_regprocedure resolves the exact function signature',
   to_regprocedure('pg_temp.signature_lookup_probe(uuid,jsonb,bigint,uuid)') is not null),
  ('to_regprocedure rejects a different signature',
   to_regprocedure('pg_temp.signature_lookup_probe(uuid,jsonb,integer,uuid)') is null);

select case when passed then 'PASS' else 'FAIL' end as result, name
from _signature_lookup_test order by name;
select count(*) filter (where passed) as passed,
       count(*) filter (where not passed) as failed,
       count(*) as total
from _signature_lookup_test;

rollback;
