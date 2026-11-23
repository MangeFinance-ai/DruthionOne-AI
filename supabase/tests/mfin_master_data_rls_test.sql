-- Druthion One -- security verification for 20260913100000 (master-data RLS).
--
-- ============================================================================
-- ⚠️ THIS FILE TESTS ISOLATION, NOT CONFIGURATION.
-- ============================================================================
-- Counting policies proves nothing: four policies that all read `using (true)`
-- count the same as four correct ones. So every assertion below SIGNS IN as a
-- specific user and asks what that user can actually do.
--
-- Signing in means two things together, and neither works alone:
--     set local role authenticated;                 -- stop being the owner
--     set local test.auth_uid                       -- become a known user
-- ⚠️ A table's OWNER bypasses RLS entirely. A test that forgets `set role` passes
--    against a completely open database, which is the one failure mode a
--    security test must not have. `assert_not_owner` below refuses to run at all
--    if the role did not change.
--
-- ── The six users the fixture provides ─────────────────────────────────────
--     alice  FINADMIN  Tenant A    full access
--     bob    FINADMIN  Tenant B    full access, other tenant
--     carol  FINREAD   Tenant A    READ only
--     erin   FINTAXCAT Tenant A    MFIN_ADM_TAX_CAT only -- no parent grant
--     dave   no grants at all
--     frank  FINADMIN  Tenant A but app_user.status = false
--
-- HOW TO RUN
--   psql "<connection string>" -v ON_ERROR_STOP=1 -f mfin_master_data_rls_fixture.sql
--   psql "<connection string>" -v ON_ERROR_STOP=1 -f ../migrations/20260913100000_mfin_master_data_rls.sql
--   psql "<connection string>" -v ON_ERROR_STOP=1 -f mfin_master_data_rls_test.sql
--
-- Changes nothing: the script ends in ROLLBACK.

\set ON_ERROR_STOP on

begin;

create or replace function pg_temp.sign_in(p_uid text) returns void language plpgsql as $$
begin
  execute format('set local role authenticated');
  execute format('set local test.auth_uid = %L', p_uid);
  execute format('set local request.jwt.claims = %L', json_build_object('sub', p_uid)::text);
end $$;

create or replace function pg_temp.sign_out() returns void language plpgsql as $$
begin
  reset role;
  set local test.auth_uid = '';
end $$;

create or replace function pg_temp.assert_not_owner() returns void language plpgsql as $$
begin
  -- ⚠️ The guard that makes every other assertion meaningful.
  if current_user = session_user then
    raise exception 'FAIL: still running as the table owner, who bypasses RLS. Every test below would pass against an open database.';
  end if;
end $$;

-- Counts rows the CURRENT user can see in a table. Dynamic here on purpose:
-- the test may loop over tables, because the test is not the security boundary.
-- The MIGRATION is, and every policy in it is written out longhand.
create or replace function pg_temp.visible(p_table text) returns int language plpgsql as $$
declare v int;
begin
  execute format('select count(*) from druthion_test.%I', p_table) into v;
  return v;
end $$;

do $$
declare
  ALICE constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';
  BOB   constant text := 'bbbbbbbb-0000-4000-8000-00000000000b';
  CAROL constant text := 'cccccccc-0000-4000-8000-00000000000c';
  DAVE  constant text := 'dddddddd-0000-4000-8000-00000000000d';
  ERIN  constant text := 'eeeeeeee-0000-4000-8000-00000000000e';
  FRANK constant text := 'ffffffff-0000-4000-8000-00000000000f';

  r record;
  v_count int;
  v_id uuid;

  -- Every id the tests need, read ONCE as the owner before anyone signs in.
  a_coa uuid; b_coa uuid;
  a_cal uuid; b_cal uuid;
  a_fy  uuid; b_fy  uuid;
  a_reg uuid; b_reg uuid;
  a_cat uuid; b_cat uuid;
  a_jur uuid; b_jur uuid;
  a_list uuid;
  b_location uuid;
  b_code_value uuid;
  b_account uuid;
  b_period uuid;
  mismatched_rate uuid;
begin
  -- ────────────────────────────────────────────────────────────────────────
  -- Collected as the table owner, deliberately. A test that can only name a
  -- Tenant B row by a query RLS already filtered cannot tell isolation from
  -- its own WHERE clause.
  -- ────────────────────────────────────────────────────────────────────────
  select id into a_coa from druthion_test.chart_of_accounts where organization_id = 1;
  select id into b_coa from druthion_test.chart_of_accounts where organization_id = 2;
  select id into a_cal from druthion_test.fiscal_calendar   where organization_id = 1;
  select id into b_cal from druthion_test.fiscal_calendar   where organization_id = 2;
  select id into a_reg from druthion_test.tax_regime        where organization_id = 1;
  select id into b_reg from druthion_test.tax_regime        where organization_id = 2;
  select fy.id into a_fy from druthion_test.fiscal_year fy where fy.fiscal_calendar_id = a_cal;
  select fy.id into b_fy from druthion_test.fiscal_year fy where fy.fiscal_calendar_id = b_cal;
  select tc.id into a_cat from druthion_test.tax_category tc where tc.tax_regime_id = a_reg;
  select tc.id into b_cat from druthion_test.tax_category tc where tc.tax_regime_id = b_reg;
  select tj.id into a_jur from druthion_test.tax_jurisdiction tj where tj.tax_regime_id = a_reg;
  select tj.id into b_jur from druthion_test.tax_jurisdiction tj where tj.tax_regime_id = b_reg;
  select id into a_list from druthion_test.code_list where list_code = 'PAYMENT_METHOD';
  select id into b_location from druthion_test.organization_location where organization_id = 2;
  select id into b_code_value from druthion_test.code_value where organization_id = 2 limit 1;
  select ac.id into b_account from druthion_test.account ac where ac.chart_of_accounts_id = b_coa;
  select ap.id into b_period from druthion_test.accounting_period ap where ap.fiscal_year_id = b_fy;
  select id into mismatched_rate from druthion_test.tax_rate where rate_code = 'RATE-MISMATCHED';

  if mismatched_rate is null then
    raise exception 'FIXTURE BROKEN: the mismatched tax_rate was not created, so group 9 would pass vacuously.';
  end if;

  -- ══════════════════════════════════════════════════════════════════════
  -- 1. Each tenant sees its own rows, across all sixteen tenant tables.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ALICE);
  perform pg_temp.assert_not_owner();

  for r in
    select * from (values
      ('legal_entity', 1), ('organization_location', 1), ('payment_term', 1),
      ('accounting_book', 1), ('chart_of_accounts', 1), ('fiscal_calendar', 1),
      ('tax_regime', 1), ('document_sequence', 1), ('project', 1),
      ('code_value', 2),                       -- one value per shared list
      ('account', 1), ('fiscal_year', 1), ('accounting_period', 1),
      ('tax_category', 1), ('tax_jurisdiction', 1),
      ('tax_rate', 1)                          -- the consistent Tenant A one only
    ) as v(tbl, expected)
  loop
    v_count := pg_temp.visible(r.tbl);
    if v_count <> r.expected then
      raise exception 'FAIL 1: Alice sees % row(s) in %, expected % (her own tenant''s).', v_count, r.tbl, r.expected;
    end if;
  end loop;
  raise notice 'PASS 1  Tenant A reads its own rows in all 16 tenant-scoped tables (direct and inherited)';

  -- ══════════════════════════════════════════════════════════════════════
  -- 2. Neither tenant can reach the other's rows -- by filter OR by id.
  -- ══════════════════════════════════════════════════════════════════════
  select count(*) into v_count from druthion_test.legal_entity where organization_id = 2;
  if v_count <> 0 then raise exception 'FAIL 2a: TENANT LEAK -- Alice reads Tenant B legal_entity.'; end if;

  select count(*) into v_count from druthion_test.organization_location where id = b_location;
  if v_count <> 0 then raise exception 'FAIL 2b: TENANT LEAK -- Alice reads a Tenant B organization_location by id.'; end if;

  select count(*) into v_count from druthion_test.chart_of_accounts where id = b_coa;
  if v_count <> 0 then raise exception 'FAIL 2c: TENANT LEAK -- Alice reads a Tenant B chart_of_accounts by id.'; end if;

  select count(*) into v_count from druthion_test.account where id = b_account;
  if v_count <> 0 then raise exception 'FAIL 2d: TENANT LEAK -- Alice reads a Tenant B account (inherited through chart_of_accounts) by id.'; end if;

  select count(*) into v_count from druthion_test.fiscal_year where id = b_fy;
  if v_count <> 0 then raise exception 'FAIL 2e: TENANT LEAK -- Alice reads a Tenant B fiscal_year by id.'; end if;

  select count(*) into v_count from druthion_test.accounting_period where id = b_period;
  if v_count <> 0 then raise exception 'FAIL 2f: TENANT LEAK -- Alice reads a Tenant B accounting_period (two hops) by id.'; end if;

  select count(*) into v_count from druthion_test.tax_category where id = b_cat;
  if v_count <> 0 then raise exception 'FAIL 2g: TENANT LEAK -- Alice reads a Tenant B tax_category by id.'; end if;

  select count(*) into v_count from druthion_test.tax_jurisdiction where id = b_jur;
  if v_count <> 0 then raise exception 'FAIL 2h: TENANT LEAK -- Alice reads a Tenant B tax_jurisdiction by id.'; end if;

  select count(*) into v_count from druthion_test.code_value where id = b_code_value;
  if v_count <> 0 then raise exception 'FAIL 2i: TENANT LEAK -- Alice reads a Tenant B code_value by id.'; end if;

  -- The mirror image, so this is isolation and not a one-directional accident.
  perform pg_temp.sign_in(BOB);
  select count(*) into v_count from druthion_test.chart_of_accounts where id = a_coa;
  if v_count <> 0 then raise exception 'FAIL 2j: TENANT LEAK -- Bob reads a Tenant A chart_of_accounts.'; end if;
  select count(*) into v_count from druthion_test.tax_category where id = a_cat;
  if v_count <> 0 then raise exception 'FAIL 2k: TENANT LEAK -- Bob reads a Tenant A tax_category.'; end if;
  raise notice 'PASS 2  neither tenant reaches the other, by filter or by primary key, in either direction';

  -- ══════════════════════════════════════════════════════════════════════
  -- 3. No grants -> nothing. The default is closed.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(DAVE);
  for r in
    select t from unnest(array[
      'legal_entity', 'organization_location', 'payment_term', 'accounting_book',
      'chart_of_accounts', 'fiscal_calendar', 'tax_regime', 'document_sequence',
      'project', 'code_value', 'account', 'fiscal_year', 'accounting_period',
      'tax_category', 'tax_jurisdiction', 'tax_rate']) as t
  loop
    v_count := pg_temp.visible(r.t);
    if v_count <> 0 then
      raise exception 'FAIL 3: a user with no grants reads % row(s) in %.', v_count, r.t;
    end if;
  end loop;
  raise notice 'PASS 3  a user with no grants reads nothing, in any of the 16 tenant tables';

  -- ══════════════════════════════════════════════════════════════════════
  -- 4. CREATE cannot cross a tenant boundary -- direct or inherited.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ALICE);

  begin
    insert into druthion_test.organization_location (organization_id, location_code, location_name)
    values (2, 'LOC-X', 'Smuggled into Tenant B');
    raise exception 'FAIL 4a: CROSS-TENANT WRITE -- Alice inserted an organization_location into Tenant B.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 4a%' then raise; end if; null;
  end;

  begin
    insert into druthion_test.code_value (organization_id, code_list_id, value_code, value_name)
    values (2, a_list, 'V-X', 'Smuggled into Tenant B');
    raise exception 'FAIL 4b: CROSS-TENANT WRITE -- Alice inserted a code_value into Tenant B.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 4b%' then raise; end if; null;
  end;

  -- ⚠️ The inherited spelling of the same attack: Alice does not name an
  --    organization at all, she names a PARENT in the other one.
  begin
    insert into druthion_test.account (chart_of_accounts_id, account_code, account_name)
    values (b_coa, 'ACC-X', 'Smuggled under a Tenant B chart');
    raise exception 'FAIL 4c: CROSS-TENANT WRITE -- Alice added an account to a Tenant B chart_of_accounts.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 4c%' then raise; end if; null;
  end;

  begin
    insert into druthion_test.fiscal_year (fiscal_calendar_id, year_code)
    values (b_cal, 'FY-X');
    raise exception 'FAIL 4d: CROSS-TENANT WRITE -- Alice added a fiscal_year to a Tenant B calendar.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 4d%' then raise; end if; null;
  end;

  begin
    insert into druthion_test.accounting_period (fiscal_year_id, period_code, period_number)
    values (b_fy, 'P-X', 2);
    raise exception 'FAIL 4e: CROSS-TENANT WRITE -- Alice added an accounting_period under a Tenant B fiscal year (two hops).';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 4e%' then raise; end if; null;
  end;

  begin
    insert into druthion_test.tax_category (tax_regime_id, category_code, category_name)
    values (b_reg, 'CAT-X', 'Smuggled');
    raise exception 'FAIL 4f: CROSS-TENANT WRITE -- Alice added a tax_category to a Tenant B regime.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 4f%' then raise; end if; null;
  end;

  begin
    insert into druthion_test.tax_jurisdiction (tax_regime_id, jurisdiction_code, jurisdiction_name)
    values (b_reg, 'JUR-X', 'Smuggled');
    raise exception 'FAIL 4g: CROSS-TENANT WRITE -- Alice added a tax_jurisdiction to a Tenant B regime.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 4g%' then raise; end if; null;
  end;
  raise notice 'PASS 4  CREATE is refused across a tenant boundary -- by organization_id AND by naming a foreign parent';

  -- …and the same user CAN create inside her own tenant, on both shapes.
  insert into druthion_test.organization_location (organization_id, location_code, location_name)
  values (1, 'LOC-A2', 'Second Tenant A location') returning id into v_id;
  if v_id is null then raise exception 'FAIL 4h: Alice could not insert into her OWN organization.'; end if;

  insert into druthion_test.account (chart_of_accounts_id, account_code, account_name)
  values (a_coa, 'ACC-A2', 'Second Tenant A account') returning id into v_id;
  if v_id is null then raise exception 'FAIL 4i: Alice could not add an account to her OWN chart.'; end if;
  raise notice 'PASS 4h CREATE works inside the caller''s own tenant, direct and inherited';

  -- ══════════════════════════════════════════════════════════════════════
  -- 5. UPDATE cannot relocate a row.
  --
  -- ⚠️ WHAT THIS DOES AND DOES NOT CATCH, measured rather than assumed.
  --    It does NOT fail when WITH CHECK is merely omitted: Postgres falls back
  --    to the USING expression for the write side, so a USING-only UPDATE policy
  --    still refuses the relocation. An earlier draft of these files claimed
  --    otherwise; the counterfactual disproved it.
  --    It DOES fail when the write side is a different, weaker expression --
  --    `with check (true)` being the easy mistake -- which is the real hole, and
  --    the reason the migration spells both clauses out rather than relying on
  --    an implicit rule nobody can review.
  -- ══════════════════════════════════════════════════════════════════════
  -- Direct: change organization_id.
  begin
    update druthion_test.organization_location set organization_id = 2 where location_code = 'LOC-A2';
    get diagnostics v_count = ROW_COUNT;
    if v_count > 0 then
      raise exception 'FAIL 5a: TENANT ESCAPE -- Alice moved an organization_location into Tenant B.';
    end if;
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 5a%' then raise; end if; null;
  end;
  select count(*) into v_count from druthion_test.organization_location
  where location_code = 'LOC-A2' and organization_id = 1;
  if v_count <> 1 then raise exception 'FAIL 5b: the organization_location row did not stay in Tenant A.'; end if;

  -- ⚠️ Inherited: REPARENTING. No organization_id is touched at all -- Alice
  --    re-points her own row at a parent in the other tenant. This is the
  --    inherited-table spelling of the tenant escape and it is why the
  --    inherited UPDATE policies evaluate the resolver in WITH CHECK too.
  begin
    update druthion_test.account set chart_of_accounts_id = b_coa where account_code = 'ACC-A2';
    get diagnostics v_count = ROW_COUNT;
    if v_count > 0 then
      raise exception 'FAIL 5c: TENANT ESCAPE -- Alice reparented an account onto a Tenant B chart_of_accounts.';
    end if;
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 5c%' then raise; end if; null;
  end;
  select count(*) into v_count from druthion_test.account
  where account_code = 'ACC-A2' and chart_of_accounts_id = a_coa;
  if v_count <> 1 then raise exception 'FAIL 5d: the account did not stay under the Tenant A chart.'; end if;

  -- And the same for the tax chain, whose reparenting would change which
  -- regime -- and therefore which tenant -- owns the category.
  begin
    update druthion_test.tax_category set tax_regime_id = b_reg where id = a_cat;
    get diagnostics v_count = ROW_COUNT;
    if v_count > 0 then
      raise exception 'FAIL 5e: TENANT ESCAPE -- Alice reparented a tax_category onto a Tenant B regime.';
    end if;
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 5e%' then raise; end if; null;
  end;
  select count(*) into v_count from druthion_test.tax_category where id = a_cat and tax_regime_id = a_reg;
  if v_count <> 1 then raise exception 'FAIL 5f: the tax_category did not stay under the Tenant A regime.'; end if;
  raise notice 'PASS 5  UPDATE cannot move ownership -- neither by organization_id nor by reparenting';

  -- ══════════════════════════════════════════════════════════════════════
  -- 6. The action split is real: READ does not imply UPDATE or DELETE.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(CAROL);   -- FINREAD in Tenant A

  if pg_temp.visible('organization_location') = 0 then
    raise exception 'FAIL 6a: a READ-only user in Tenant A cannot read organization_location.';
  end if;
  if pg_temp.visible('account') = 0 then
    raise exception 'FAIL 6b: a READ-only user in Tenant A cannot read account (inherited).';
  end if;

  delete from druthion_test.organization_location where location_code = 'LOC-A2';
  get diagnostics v_count = ROW_COUNT;
  if v_count > 0 then raise exception 'FAIL 6c: a user without DELETE removed % organization_location row(s).', v_count; end if;

  delete from druthion_test.account where account_code = 'ACC-A2';
  get diagnostics v_count = ROW_COUNT;
  if v_count > 0 then raise exception 'FAIL 6d: a user without DELETE removed % account row(s) (inherited table).', v_count; end if;

  delete from druthion_test.code_value where organization_id = 1;
  get diagnostics v_count = ROW_COUNT;
  if v_count > 0 then raise exception 'FAIL 6e: a user without DELETE removed % code_value row(s).', v_count; end if;

  update druthion_test.organization_location set location_name = 'Renamed by Carol' where location_code = 'LOC-A2';
  get diagnostics v_count = ROW_COUNT;
  if v_count > 0 then raise exception 'FAIL 6f: a user without UPDATE changed % row(s).', v_count; end if;

  begin
    insert into druthion_test.organization_location (organization_id, location_code, location_name)
    values (1, 'LOC-C', 'Created by Carol');
    raise exception 'FAIL 6g: a user without CREATE inserted a row.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 6g%' then raise; end if; null;
  end;
  raise notice 'PASS 6  a READ-only user reads but cannot create, update or delete -- direct or inherited';

  -- …and a user who DOES hold DELETE can, on both shapes.
  perform pg_temp.sign_in(ALICE);
  delete from druthion_test.account where account_code = 'ACC-A2';
  get diagnostics v_count = ROW_COUNT;
  if v_count <> 1 then raise exception 'FAIL 6h: a user holding DELETE could not delete their own inherited row.'; end if;

  delete from druthion_test.organization_location where location_code = 'LOC-A2';
  get diagnostics v_count = ROW_COUNT;
  if v_count <> 1 then raise exception 'FAIL 6i: a user holding DELETE could not delete their own direct row.'; end if;
  raise notice 'PASS 6h DELETE works for a user who holds the privilege';

  -- ══════════════════════════════════════════════════════════════════════
  -- 7. ⚠️ A CHILD GRANT IS ENOUGH. The parent grant is not also required.
  --
  -- Erin holds MFIN_ADM_TAX_CAT and nothing else. tax_category's ownership
  -- runs through tax_regime, which she may NOT read. Written as a plain
  -- subquery, the policy would be filtered by tax_regime's own RLS and Erin
  -- would see zero categories -- a working grant that renders an empty screen.
  -- The security-definer resolver is what prevents that.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ERIN);

  if pg_temp.visible('tax_regime') <> 0 then
    raise exception 'FAIL 7a: Erin has no MFIN_ADM_TAX_REGIME grant but reads tax_regime -- the premise of this test is broken.';
  end if;
  v_count := pg_temp.visible('tax_category');
  if v_count <> 1 then
    raise exception 'FAIL 7b: Erin holds MFIN_ADM_TAX_CAT in Tenant A but sees % tax_category row(s), expected 1. The child policy is being filtered by the PARENT table''s RLS.', v_count;
  end if;
  -- Still isolated: the child grant reaches her tenant, not the other one.
  select count(*) into v_count from druthion_test.tax_category where id = b_cat;
  if v_count <> 0 then raise exception 'FAIL 7c: TENANT LEAK -- Erin reads a Tenant B tax_category.'; end if;
  -- And it is still only the ONE screen she holds.
  if pg_temp.visible('tax_jurisdiction') <> 0 then
    raise exception 'FAIL 7d: Erin holds no MFIN_ADM_TAX_JURIS grant but reads tax_jurisdiction.';
  end if;
  raise notice 'PASS 7  an inherited table needs only its OWN grant -- not the parent screen''s -- and stays tenant-isolated';

  -- ══════════════════════════════════════════════════════════════════════
  -- 8. tax_rate: the consistent rows, each to its own tenant.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ALICE);
  select count(*) into v_count from druthion_test.tax_rate where rate_code = 'RATE-CONSISTENT-1';
  if v_count <> 1 then raise exception 'FAIL 8a: Alice cannot read her own consistent tax_rate.'; end if;
  select count(*) into v_count from druthion_test.tax_rate where rate_code = 'RATE-CONSISTENT-2';
  if v_count <> 0 then raise exception 'FAIL 8b: TENANT LEAK -- Alice reads Tenant B''s tax_rate.'; end if;

  perform pg_temp.sign_in(BOB);
  select count(*) into v_count from druthion_test.tax_rate where rate_code = 'RATE-CONSISTENT-2';
  if v_count <> 1 then raise exception 'FAIL 8c: Bob cannot read his own consistent tax_rate.'; end if;
  select count(*) into v_count from druthion_test.tax_rate where rate_code = 'RATE-CONSISTENT-1';
  if v_count <> 0 then raise exception 'FAIL 8d: TENANT LEAK -- Bob reads Tenant A''s tax_rate.'; end if;
  raise notice 'PASS 8  a consistent tax_rate is visible to exactly one tenant';

  -- ══════════════════════════════════════════════════════════════════════
  -- 9. ⚠️ tax_rate: THE DUAL PATH. Both halves must agree, or nobody sees it.
  --
  -- The fixture holds a row whose CATEGORY belongs to Tenant A and whose
  -- JURISDICTION belongs to Tenant B. Nothing in the schema forbids it.
  --
  -- A policy that scoped by the category's regime would show it to Alice. One
  -- that scoped by the jurisdiction's regime would show it to Bob. Either is a
  -- leak, because the other half of the row belongs to somebody else. The only
  -- correct answer is that a row whose two owners disagree belongs to NEITHER.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ALICE);
  select count(*) into v_count from druthion_test.tax_rate where id = mismatched_rate;
  if v_count <> 0 then
    raise exception 'FAIL 9a: TENANT LEAK -- Alice reads the mismatched tax_rate. The policy is scoping by the CATEGORY path alone; the jurisdiction on that row belongs to Tenant B.';
  end if;

  perform pg_temp.sign_in(BOB);
  select count(*) into v_count from druthion_test.tax_rate where id = mismatched_rate;
  if v_count <> 0 then
    raise exception 'FAIL 9b: TENANT LEAK -- Bob reads the mismatched tax_rate. The policy is scoping by the JURISDICTION path alone; the category on that row belongs to Tenant A.';
  end if;
  raise notice 'PASS 9  a pre-existing inconsistent tax_rate is invisible to BOTH tenants, not exposed to either';

  -- The same consistency requirement on INSERT: Alice may not assemble one.
  perform pg_temp.sign_in(ALICE);
  begin
    insert into druthion_test.tax_rate (tax_category_id, tax_jurisdiction_id, rate_code, rate_percent)
    values (a_cat, b_jur, 'RATE-X', 5);
    raise exception 'FAIL 9c: Alice created a tax_rate pairing her own category with a Tenant B jurisdiction.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 9c%' then raise; end if; null;
  end;

  -- …and the mirror: her own jurisdiction with a foreign category.
  begin
    insert into druthion_test.tax_rate (tax_category_id, tax_jurisdiction_id, rate_code, rate_percent)
    values (b_cat, a_jur, 'RATE-Y', 5);
    raise exception 'FAIL 9d: Alice created a tax_rate pairing a Tenant B category with her own jurisdiction.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 9d%' then raise; end if; null;
  end;

  -- A NULL half resolves to no organization at all, and must also be refused.
  begin
    insert into druthion_test.tax_rate (tax_category_id, tax_jurisdiction_id, rate_code, rate_percent)
    values (a_cat, null, 'RATE-Z', 5);
    raise exception 'FAIL 9e: Alice created a tax_rate with no jurisdiction, which resolves to no owner.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 9e%' then raise; end if; null;
  end;

  -- A consistent pair inside her own tenant DOES work -- the rule is
  -- consistency, not a blanket refusal.
  insert into druthion_test.tax_rate (tax_category_id, tax_jurisdiction_id, rate_code, rate_percent)
  values (a_cat, a_jur, 'RATE-OK', 7) returning id into v_id;
  if v_id is null then raise exception 'FAIL 9f: Alice could not create a consistent tax_rate in her own tenant.'; end if;
  raise notice 'PASS 9c INSERT enforces the same both-paths-agree rule, and still allows a consistent pair';

  -- UPDATE enforces it too: she may not walk a good row into a bad pairing.
  begin
    update druthion_test.tax_rate set tax_jurisdiction_id = b_jur where id = v_id;
    get diagnostics v_count = ROW_COUNT;
    if v_count > 0 then
      raise exception 'FAIL 9g: Alice updated a consistent tax_rate into a cross-tenant pairing.';
    end if;
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 9g%' then raise; end if; null;
  end;
  select count(*) into v_count from druthion_test.tax_rate where id = v_id and tax_jurisdiction_id = a_jur;
  if v_count <> 1 then raise exception 'FAIL 9h: the tax_rate did not stay consistent.'; end if;
  delete from druthion_test.tax_rate where id = v_id;
  raise notice 'PASS 9g UPDATE enforces both-paths-agree as well, so a good row cannot be walked into a bad pairing';

  -- ══════════════════════════════════════════════════════════════════════
  -- 10. GLOBAL reference data: readable by signed-in users, writable by none.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ALICE);
  v_count := pg_temp.visible('currency');
  if v_count <> 3 then raise exception 'FAIL 10a: Alice sees % currency rows, expected all 3 -- global reference data is not tenant-filtered.', v_count; end if;
  v_count := pg_temp.visible('code_list');
  if v_count <> 2 then raise exception 'FAIL 10b: Alice sees % code_list rows, expected all 2.', v_count; end if;

  -- ⚠️ And so does a user in the OTHER tenant. That is the point of global.
  perform pg_temp.sign_in(BOB);
  if pg_temp.visible('currency') <> 3 then raise exception 'FAIL 10c: Bob cannot read the global currency list.'; end if;

  -- ⚠️ Even a user with no MFIN grants at all -- the screen is gated by
  --    MFIN_ADM_CURRENCY in the navigation tree; the ROWS are not tenant data.
  perform pg_temp.sign_in(DAVE);
  if pg_temp.visible('currency') <> 3 then raise exception 'FAIL 10d: a provisioned user cannot read the global currency list.'; end if;

  -- ⚠️ …but a DEACTIVATED user cannot. This is the assertion that separates the
  --    policy from `using (true)`, which would let Frank keep reading.
  perform pg_temp.sign_in(FRANK);
  v_count := pg_temp.visible('currency');
  if v_count <> 0 then
    raise exception 'FAIL 10e: a deactivated app_user reads % currency row(s). The global policy is effectively `using (true)`.', v_count;
  end if;
  if pg_temp.visible('code_list') <> 0 then
    raise exception 'FAIL 10f: a deactivated app_user reads code_list.';
  end if;

  -- Writes are refused for everyone, by the missing GRANT (a hard error, not a
  -- silent zero-row result -- the frontend can tell the two apart).
  perform pg_temp.sign_in(ALICE);
  begin
    insert into druthion_test.currency (currency_code, currency_name) values ('XXX','Invented');
    raise exception 'FAIL 10g: a full-access user inserted a currency. Global reference data is operator-managed.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 10g%' then raise; end if; null;
  end;

  begin
    update druthion_test.currency set currency_name = 'Renamed' where currency_code = 'USD';
    raise exception 'FAIL 10h: a full-access user updated a currency.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 10h%' then raise; end if; null;
  end;

  begin
    delete from druthion_test.currency where currency_code = 'GBP';
    raise exception 'FAIL 10i: a full-access user deleted a currency.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 10i%' then raise; end if; null;
  end;

  begin
    insert into druthion_test.code_list (list_code, list_name) values ('NEW','Invented');
    raise exception 'FAIL 10j: a full-access user inserted a code_list.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 10j%' then raise; end if; null;
  end;

  begin
    delete from druthion_test.code_list where list_code = 'COST_CENTRE';
    raise exception 'FAIL 10k: a full-access user deleted a code_list.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 10k%' then raise; end if; null;
  end;
  raise notice 'PASS 10 global reference data reads for active users in every tenant, stops for a deactivated one, and is unwritable by all';

  -- ══════════════════════════════════════════════════════════════════════
  -- 11. ⚠️ code_value is NOT scoped through its global list.
  --
  -- Both tenants' values hang off the SAME code_list rows. If the policy had
  -- inherited tenancy from the list -- the shape the rejected discovery draft
  -- would have generated, since code_list_id is a foreign key -- every tenant's
  -- values would be visible to every other tenant. It is DIRECT for this reason.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ALICE);
  select count(*) into v_count from druthion_test.code_value where code_list_id = a_list;
  if v_count <> 1 then
    raise exception 'FAIL 11a: Alice sees % values on the shared PAYMENT_METHOD list, expected only her own 1.', v_count;
  end if;
  select count(*) into v_count from druthion_test.code_value where organization_id = 2;
  if v_count <> 0 then
    raise exception 'FAIL 11b: TENANT LEAK -- Alice reads Tenant B code_values, which share her list rows.';
  end if;
  raise notice 'PASS 11 code_value is tenant-scoped by its own organization_id, not by the global list it hangs off';

  perform pg_temp.sign_out();
end $$;

-- The policies that now exist, for the record.
reset role;
select tablename, policyname, cmd,
       case when qual is null then '-' else 'USING' end as read_side,
       case when with_check is null then '-' else 'WITH CHECK' end as write_side
from pg_policies
where schemaname = 'druthion_test'
  and policyname like 'mfin_%'
  and tablename not in ('customer', 'vendor')
order by tablename, cmd;

-- ⚠️ Final sweep, over the whole schema rather than a list, so a policy added
--    to a table nobody remembered is still caught.
do $$
declare v_count int; v_detail text;
begin
  select count(*), string_agg(tablename || '.' || policyname, ', ')
    into v_count, v_detail
  from pg_policies
  where schemaname = 'druthion_test'
    and (qual = 'true' or with_check = 'true')
    and tablename not in ('customer', 'vendor');
  if v_count > 0 then
    raise exception 'FAIL: % policy/policies use an unconditional true: %', v_count, v_detail;
  end if;
  raise notice 'PASS  no policy in druthion_test uses an unconditional true';

  -- customer/vendor belong to 20260911133000 and must be exactly as they were.
  select count(*) into v_count from pg_policies
  where schemaname = 'druthion_test' and tablename in ('customer','vendor');
  if v_count <> 8 then
    raise exception 'FAIL: customer/vendor hold % policies, expected the 8 that 20260911133000 created.', v_count;
  end if;
  raise notice 'PASS  customer/vendor policies untouched (8)';

  -- Every tenant table must have all four actions covered. A missing DELETE
  -- policy is not a lockout that shows up in testing -- it is a silent
  -- zero-rows-affected that looks like the delete worked.
  select string_agg(t.tbl, ', ' order by t.tbl) into v_detail
  from unnest(array[
    'legal_entity','organization_location','payment_term','accounting_book',
    'chart_of_accounts','fiscal_calendar','tax_regime','document_sequence',
    'project','code_value','account','fiscal_year','accounting_period',
    'tax_category','tax_jurisdiction','tax_rate']) as t(tbl)
  where (select count(*) from pg_policies p
         where p.schemaname = 'druthion_test' and p.tablename = t.tbl
           and p.policyname like 'mfin_%') <> 4;
  if v_detail is not null then
    raise exception 'FAIL: these tenant tables do not have all four action policies: %', v_detail;
  end if;
  raise notice 'PASS  all 16 tenant tables carry 4 policies each (64), plus 2 global read-only (66)';
  raise notice '--- MFIN master-data RLS verified ---';
end $$;

rollback;
