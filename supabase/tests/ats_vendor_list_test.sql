-- TEST ONLY — Gate 1 scratch database (run_all.sh: ${DB}_g1): 00_stub_platform.sql, 05_stub_mfin_vendor_columns.sql,
-- core, 73-79, 10_fixtures.sql, ats_g1_pre_snapshot.sql, then 90_ats_vendor_list_PROPOSED.sql. No earlier test file
-- has run on this database, so the fixtures are pristine. Same convention as the other ats tests: one DO block per
-- test, then `select 'PASS: <name>'`. Everything runs on STUB platform helpers.
-- This file also creates the g1_test helpers reused by the 91, 92 and 93 test files.
-- Fixture rows added here (additive, as postgres):
--   e_vendor      aaaaaaaa-0000-0000-0000-0000000000e1  org 1, ATS_VENDOR READ only
--   e_submission  aaaaaaaa-0000-0000-0000-0000000000e2  org 1, ATS_SUBMISSION READ only
--   e_opening     aaaaaaaa-0000-0000-0000-0000000000e3  org 1, ATS_OPENING READ only
--   e_wrong       aaaaaaaa-0000-0000-0000-0000000000e4  org 1, ATS_CANDIDATE READ + ATS_VENDOR CREATE (wrong interface / wrong privilege)
--   e_empty       cccccccc-0000-0000-0000-0000000000e5  org 3 (no vendors), ATS_VENDOR READ
--   vendor        0000000a-...-0002 org 1 'Alpha Vendor', status INACTIVE, with a tax id and bank number that must never leave
create schema g1_test;
grant usage on schema g1_test to authenticated, anon;

-- Impersonation mirrors PostgREST: jwt sub claim + SET LOCAL ROLE. p_uid null = authenticated with no jwt.
create function g1_test.t_as(p_uid uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(p_uid::text, ''), true);
  execute 'set local role authenticated';
end $$;
create function g1_test.t_admin() returns void language plpgsql as $$
begin
  execute 'reset role';
  perform set_config('request.jwt.claim.sub', '', true);
end $$;
-- 'OK' or '<sqlstate>|<hint>|<message>' of running p_sql as p_uid.
create function g1_test.err(p_uid uuid, p_sql text) returns text language plpgsql as $$
declare st text; h text; m text;
begin
  perform g1_test.t_as(p_uid);
  begin
    execute p_sql;
  exception when others then
    get stacked diagnostics st = returned_sqlstate, h = pg_exception_hint, m = message_text;
    perform g1_test.t_admin();
    return st || '|' || coalesce(h, '') || '|' || m;
  end;
  perform g1_test.t_admin();
  return 'OK';
end $$;
create function g1_test.x(p_uid uuid, p_sql text, p_state text) returns text language plpgsql as $$
declare r text := g1_test.err(p_uid, p_sql);
begin
  if split_part(r, '|', 1) <> p_state then raise exception 'expected % got % for: %', p_state, r, p_sql; end if;
  return r;
end $$;
create function g1_test.run(p_uid uuid, p_sql text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform g1_test.t_as(p_uid);
  execute p_sql into r;
  perform g1_test.t_admin();
  return r;
end $$;
-- Row count of a direct statement run as p_uid (RLS applies).
create function g1_test.n(p_uid uuid, p_sql text) returns bigint language plpgsql as $$
declare c bigint;
begin
  perform g1_test.t_as(p_uid);
  execute p_sql;
  get diagnostics c = row_count;
  perform g1_test.t_admin();
  return c;
end $$;
-- Exactly one audit row for the call; its detail has exactly p_keys; the secret text is nowhere in it.
create function g1_test.audit1(p_r jsonb, p_entity text, p_action text, p_keys text[], p_secret text) returns ats.audit_event language plpgsql as $$
declare a ats.audit_event; c int;
begin
  select count(*) into c from ats.audit_event where correlation_id = (p_r->>'correlation_id')::uuid;
  if c <> 1 then raise exception 'expected 1 audit row, got % for %', c, p_r; end if;
  select * into a from ats.audit_event where correlation_id = (p_r->>'correlation_id')::uuid;
  if (a.entity_type, a.action) is distinct from (p_entity, p_action) then raise exception 'audit row is %/%', a.entity_type, a.action; end if;
  if (select array_agg(k order by k) from jsonb_object_keys(a.detail) k) is distinct from (select array_agg(k order by k) from unnest(p_keys) k) then
    raise exception 'audit detail keys are %', a.detail;
  end if;
  if p_secret is not null and position(p_secret in to_jsonb(a)::text) > 0 then raise exception 'secret text in audit row %', a; end if;
  return a;
end $$;
grant execute on all functions in schema g1_test to authenticated, anon;

insert into admin.organization values (3, 'Org C');
insert into admin.test_membership values
  ('aaaaaaaa-0000-0000-0000-0000000000e1', 1, false), ('aaaaaaaa-0000-0000-0000-0000000000e2', 1, false),
  ('aaaaaaaa-0000-0000-0000-0000000000e3', 1, false), ('aaaaaaaa-0000-0000-0000-0000000000e4', 1, false),
  ('cccccccc-0000-0000-0000-0000000000e5', 3, false);
insert into admin.test_interface_grant values
  ('aaaaaaaa-0000-0000-0000-0000000000e1', 1, 'ATS_VENDOR', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000e2', 1, 'ATS_SUBMISSION', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000e3', 1, 'ATS_OPENING', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000e4', 1, 'ATS_CANDIDATE', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000e4', 1, 'ATS_VENDOR', 'CREATE'),
  ('cccccccc-0000-0000-0000-0000000000e5', 3, 'ATS_VENDOR', 'READ');
insert into mfin.vendor (id, organization_id, vendor_name, vendor_code, status, tax_identifier, bank_account_number)
values ('0000000a-0000-0000-0000-000000000002', 1, 'Alpha Vendor', 'V-ALPHA', 'INACTIVE', 'TAX-SECRET-1', 'BANK-SECRET-1');
update mfin.vendor set vendor_code = 'V-A', tax_identifier = 'TAX-SECRET-2', bank_account_number = 'BANK-SECRET-2'
 where id = '0000000a-0000-0000-0000-000000000001';
update mfin.vendor set vendor_code = 'V-B', tax_identifier = 'TAX-SECRET-3' where id = '0000000b-0000-0000-0000-000000000001';

-- @test v90_allowed_shapes_exactly_three_keys
-- Each of the three interfaces alone is enough (any-of); so is the full recruiter. Ordered by vendor_name; all
-- statuses returned (the INACTIVE vendor is listed); every element has exactly id, vendor_code, vendor_name.
do $$
declare u uuid; r jsonb; e jsonb;
begin
  foreach u in array array['aaaaaaaa-0000-0000-0000-0000000000e1','aaaaaaaa-0000-0000-0000-0000000000e2',
                           'aaaaaaaa-0000-0000-0000-0000000000e3','aaaaaaaa-0000-0000-0000-000000000001']::uuid[] loop
    r := g1_test.run(u, 'select ats.fn_list_vendors()');
    if r is distinct from '[{"id":"0000000a-0000-0000-0000-000000000002","vendor_code":"V-ALPHA","vendor_name":"Alpha Vendor"},
                            {"id":"0000000a-0000-0000-0000-000000000001","vendor_code":"V-A","vendor_name":"Vendor A"}]'::jsonb then
      raise exception 'unexpected list for %: %', u, r;
    end if;
    for e in select * from jsonb_array_elements(r) loop
      if (select array_agg(k order by k) from jsonb_object_keys(e) k) is distinct from array['id','vendor_code','vendor_name'] then
        raise exception 'keys are not exactly three: %', e;
      end if;
    end loop;
    if r::text ~* 'secret|inactive|active|tax|bank|status|organization' then raise exception 'leak: %', r; end if;
  end loop;
end $$;
select 'PASS: v90_allowed_shapes_exactly_three_keys';

-- @test v90_denied_42501
-- None of the three interfaces (or the right interface with the wrong privilege) -> 42501. Must-change-password ->
-- 42501 + hint. No jwt -> 42501. anon has no EXECUTE at all (42501 from Postgres itself).
do $$
declare r text;
begin
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000000e4', 'select ats.fn_list_vendors()', '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000002', 'select ats.fn_list_vendors()', '42501');
  r := g1_test.x('aaaaaaaa-0000-0000-0000-000000000003', 'select ats.fn_list_vendors()', '42501');
  if split_part(r, '|', 2) <> 'must_change_password' then raise exception 'must-change hint missing: %', r; end if;
  perform g1_test.x(null, 'select ats.fn_list_vendors()', '42501');
  set local role anon;
  begin
    perform ats.fn_list_vendors();
    raise exception 'anon executed fn_list_vendors';
  exception when insufficient_privilege then null;
  end;
  reset role;
end $$;
select 'PASS: v90_denied_42501';

-- @test v90_cross_org_absent
-- Org 2 sees only its vendor; no org 1 id appears. An organization with no vendor gets '[]' (not null).
do $$
declare r jsonb;
begin
  r := g1_test.run('bbbbbbbb-0000-0000-0000-000000000001', 'select ats.fn_list_vendors()');
  if r is distinct from '[{"id":"0000000b-0000-0000-0000-000000000001","vendor_code":"V-B","vendor_name":"Vendor B"}]'::jsonb then
    raise exception 'org 2 list: %', r;
  end if;
  if g1_test.run('aaaaaaaa-0000-0000-0000-000000000001', 'select ats.fn_list_vendors()')::text like '%0000000b-%' then
    raise exception 'org 2 vendor visible to org 1';
  end if;
  r := g1_test.run('cccccccc-0000-0000-0000-0000000000e5', 'select ats.fn_list_vendors()');
  if r is distinct from '[]'::jsonb then raise exception 'empty org list: %', r; end if;
end $$;
select 'PASS: v90_cross_org_absent';

-- @test v90_read_only_and_no_table_grant
-- No audit row, vendor rows unchanged, and the caller still has no direct path to mfin.vendor (stub: no grant, 42501).
do $$
declare
  v_a bigint := (select count(*) from ats.audit_event);
  v_h text := (select md5(string_agg(to_jsonb(v)::text, ',' order by id)) from mfin.vendor v);
begin
  perform g1_test.run('aaaaaaaa-0000-0000-0000-000000000001', 'select ats.fn_list_vendors()');
  if (select count(*) from ats.audit_event) <> v_a then raise exception 'audit row written by a read'; end if;
  if (select md5(string_agg(to_jsonb(v)::text, ',' order by id)) from mfin.vendor v) <> v_h then raise exception 'vendor rows changed'; end if;
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001', 'select tax_identifier from mfin.vendor', '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001', 'select vendor_name from mfin.vendor', '42501');
end $$;
select 'PASS: v90_read_only_and_no_table_grant';
