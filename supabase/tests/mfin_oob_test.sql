-- Behaviour and contract suite for the MFIN OOB migrations.
--   20260923100000_mfin_oob_foundation.sql
--   20260923110000_mfin_oob_provisioning.sql
--
-- Run AFTER supabase/tests/mfin_oob_fixture.sql and AFTER both migrations.
--
-- ⚠️ EVERY RESULT IS TALLIED AND THE CLOSING BLOCK RAISES. A suite whose only
--    signal is a NOTICE passes when it is broken — psql's exit status ignores
--    notices. The expected count is asserted too, so a check that was deleted
--    or skipped fails the run.

\set ON_ERROR_STOP on

drop table if exists pg_temp.t_result;
create temporary table pg_temp.t_result (seq serial, pass boolean, label text);

create or replace function pg_temp.ok(p_pass boolean, p_label text) returns void
language plpgsql as $$
begin
  insert into pg_temp.t_result (pass, label) values (coalesce(p_pass, false), p_label);
  raise notice '%', case when coalesce(p_pass, false) then 'PASS ' else 'FAIL ' end || p_label;
end $$;

-- Runs a statement as a signed-in user, returning 'OK' or 'RAISED: <message>'.
create or replace function pg_temp.as_user(p_uid text, p_sql text) returns text
language plpgsql as $$
begin
  perform set_config('role', 'authenticated', true);
  perform set_config('test.auth_uid', p_uid, true);
  begin
    execute p_sql;
    perform set_config('role', 'none', true);
    return 'OK';
  exception when others then
    perform set_config('role', 'none', true);
    return 'RAISED: ' || sqlerrm;
  end;
end $$;

\set ALICE '''11111111-1111-4111-8111-111111111111'''
\set MALLORY '''22222222-2222-4222-8222-222222222222'''
\set LE_A '''aaaaaaaa-0000-4000-8000-000000000001'''
\set LE_B '''bbbbbbbb-0000-4000-8000-000000000002'''

-- ════════════════════════════════════════════════════════════════════════════
-- A. ACCOUNT FLAGS AND THE FOUR SEMANTICS
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_missing text;
begin
  select string_agg(c, ', ') into v_missing
  from (values ('control_account'),('allow_manual_posting'),('customer_required'),
               ('vendor_required'),('project_required'),('department_required'),
               ('resource_required'),('tax_code_required'),('reconciliation_required')) as t(c)
  where not exists (
    select 1 from information_schema.columns
    where table_schema='druthion_test' and table_name='account' and column_name=t.c);
  perform pg_temp.ok(v_missing is null, 'A1 all nine account flags exist (missing: '||coalesce(v_missing,'none')||')');
end $$;

-- ⚠️ THE CONSTRAINT IS THE POINT. Each of the three impossible combinations is
--    attempted; each must be refused. Without this the semantics are a comment.
do $$
declare v_coa uuid; v_r text;
begin
  select id into v_coa from druthion_test.chart_of_accounts limit 1;
  if v_coa is null then
    insert into druthion_test.chart_of_accounts (organization_id, legal_entity_id, coa_code, coa_name, created_by, updated_by)
    values (1, 'aaaaaaaa-0000-4000-8000-000000000001', 'TMP', 'tmp',
            '11111111-1111-4111-8111-111111111111','11111111-1111-4111-8111-111111111111')
    returning id into v_coa;
  end if;

  v_r := pg_temp.as_user('11111111-1111-4111-8111-111111111111', format($f$
    insert into druthion_test.account (chart_of_accounts_id, account_code, account_name,
      account_type_code, normal_balance_code, allow_posting, allow_manual_posting,
      created_by, updated_by)
    values (%L,'T1','header that allows manual posting','ASSET','DEBIT', false, true,
            '11111111-1111-4111-8111-111111111111','11111111-1111-4111-8111-111111111111')$f$, v_coa));
  perform pg_temp.ok(v_r like 'RAISED:%', 'A2 a non-posting header cannot allow manual posting');

  v_r := pg_temp.as_user('11111111-1111-4111-8111-111111111111', format($f$
    insert into druthion_test.account (chart_of_accounts_id, account_code, account_name,
      account_type_code, normal_balance_code, allow_posting, allow_manual_posting, control_account,
      created_by, updated_by)
    values (%L,'T2','control account that is not postable','ASSET','DEBIT', false, false, true,
            '11111111-1111-4111-8111-111111111111','11111111-1111-4111-8111-111111111111')$f$, v_coa));
  perform pg_temp.ok(v_r like 'RAISED:%', 'A3 a control account must be postable');

  v_r := pg_temp.as_user('11111111-1111-4111-8111-111111111111', format($f$
    insert into druthion_test.account (chart_of_accounts_id, account_code, account_name,
      account_type_code, normal_balance_code, allow_posting, allow_manual_posting, control_account,
      created_by, updated_by)
    values (%L,'T3','hand-postable control account','ASSET','DEBIT', true, true, true,
            '11111111-1111-4111-8111-111111111111','11111111-1111-4111-8111-111111111111')$f$, v_coa));
  perform pg_temp.ok(v_r like 'RAISED:%', 'A4 a control account can never be hand-posted');

  delete from druthion_test.account where chart_of_accounts_id = v_coa and account_code in ('T1','T2','T3');
  delete from druthion_test.chart_of_accounts where coa_code = 'TMP';
end $$;

-- ⚠️ THE DEFECT THIS SUITE EXISTS FOR. The draft set control_account = true for
--    every non-posting row; the spec must do the opposite.
do $$
declare v_headers int; v_controls int; v_header_controls int;
begin
  select count(*) into v_headers from druthion_test.fn_mfin_oob_account_spec() where not allow_posting;
  select count(*) into v_controls from druthion_test.fn_mfin_oob_account_spec() where control_account;
  select count(*) into v_header_controls
  from druthion_test.fn_mfin_oob_account_spec() where not allow_posting and control_account;

  perform pg_temp.ok(v_headers = 5, 'A5 the spec has five non-posting headers (found '||v_headers||')');
  perform pg_temp.ok(v_controls = 4, 'A6 the spec has four control accounts (found '||v_controls||')');
  perform pg_temp.ok(v_header_controls = 0, 'A7 ⚠️ no header is labelled a control account');
  perform pg_temp.ok(
    (select bool_and(allow_posting and not allow_manual_posting)
     from druthion_test.fn_mfin_oob_account_spec() where control_account),
    'A8 every control account is postable and manual-restricted');
  perform pg_temp.ok(
    (select array_agg(account_code order by account_code)
     from druthion_test.fn_mfin_oob_account_spec() where control_account)
      = array['1040','1100','2000','2990'],
    'A9 the control accounts are AR, AP, undeposited funds and suspense');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- B. DOCUMENT TYPE VOCABULARY
-- ════════════════════════════════════════════════════════════════════════════
do $$
begin
  perform pg_temp.ok(
    (select array_agg(document_type_code order by document_type_code)
     from druthion_test.fn_mfin_oob_document_type_spec())
      = array['AP_INVOICE','AP_PAYMENT','AR_INVOICE','AR_RECEIPT'],
    'B1 ⚠️ the four canonical sequence types, and only those');

  perform pg_temp.ok(
    not exists (select 1 from druthion_test.fn_mfin_oob_document_type_spec()
                where document_type_code in ('RECEIPT','PAYMENT','JOURNAL_ENTRY')),
    'B2 ⚠️ RECEIPT / PAYMENT / JOURNAL_ENTRY are not seeded — nothing asks for them');

  perform pg_temp.ok(
    (select array_agg(value_code order by value_code) from druthion_test.fn_mfin_oob_code_value_spec()
     where list_code = 'DOCUMENT_TYPE')
      = array['AP_INVOICE','AP_PAYMENT','AR_INVOICE','AR_RECEIPT'],
    'B3 the DOCUMENT_TYPE code list repeats the same four codes');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- C. PROVISIONING SECURITY
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_def boolean; v_cfg text[]; v_args text; v_r text;
begin
  select p.prosecdef, p.proconfig, pg_get_function_arguments(p.oid)
    into v_def, v_cfg, v_args
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname='druthion_test' and p.proname='fn_mfin_provision_simple_consulting';

  perform pg_temp.ok(v_def, 'C1 provisioning is SECURITY DEFINER');
  perform pg_temp.ok(v_cfg @> array['search_path=druthion_test, pg_temp'],
    'C2 search_path is pinned (got '||coalesce(array_to_string(v_cfg,','),'none')||')');
  perform pg_temp.ok(v_args not like '%actor%',
    'C3 ⚠️ no caller-supplied actor parameter (signature: '||v_args||')');
  perform pg_temp.ok(v_args not like '%organization%',
    'C4 ⚠️ no caller-supplied organization parameter');
  perform pg_temp.ok(
    not has_function_privilege('anon','druthion_test.fn_mfin_provision_simple_consulting(uuid,text)','execute'),
    'C5 anon cannot execute it');

  -- Unauthenticated: auth.uid() is null.
  v_r := pg_temp.as_user('', 'select druthion_test.fn_mfin_provision_simple_consulting(''aaaaaaaa-0000-4000-8000-000000000001''::uuid)');
  perform pg_temp.ok(v_r like '%Not authenticated%', 'C6 refuses an unauthenticated caller');

  -- Signed in, but holds no interface grants.
  v_r := pg_temp.as_user('22222222-2222-4222-8222-222222222222',
    'select druthion_test.fn_mfin_provision_simple_consulting(''aaaaaaaa-0000-4000-8000-000000000001''::uuid)');
  perform pg_temp.ok(v_r like '%do not have permission%',
    'C7 ⚠️ refuses a signed-in user without CREATE on the five interfaces');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- D. FIRST PROVISIONING (US)
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_out jsonb; v_coa uuid;
begin
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid','11111111-1111-4111-8111-111111111111',true);
  v_out := druthion_test.fn_mfin_provision_simple_consulting('aaaaaaaa-0000-4000-8000-000000000001'::uuid, 'US');
  perform set_config('role','none',true);

  select id into v_coa from druthion_test.chart_of_accounts
  where legal_entity_id='aaaaaaaa-0000-4000-8000-000000000001' and coa_code='SIMPLE-IT-CONSULTING';

  perform pg_temp.ok(v_coa is not null, 'D1 the chart of accounts was created');
  perform pg_temp.ok((v_out->>'accounts_created')::int =
    (select count(*) from druthion_test.fn_mfin_oob_account_spec()),
    'D2 every account in the spec was created');
  perform pg_temp.ok(
    (select count(*) from druthion_test.account where chart_of_accounts_id=v_coa and parent_account_id is not null)
      = (select count(*) from druthion_test.fn_mfin_oob_account_spec() where parent_code is not null),
    'D3 every child account is wired to its parent');
  perform pg_temp.ok(
    (select bool_and(a.created_by = '11111111-1111-4111-8111-111111111111')
     from druthion_test.account a where a.chart_of_accounts_id = v_coa),
    'D4 ⚠️ created_by is the caller''s auth.uid(), not a parameter');
  perform pg_temp.ok((v_out->>'payment_terms_created')::int = 7, 'D5 seven payment terms');
  perform pg_temp.ok((v_out->>'service_items_created')::int = 12, 'D6 twelve service items');
  perform pg_temp.ok((v_out->>'document_sequences_created')::int = 4, 'D7 four document sequences');
  perform pg_temp.ok(
    (select array_agg(distinct document_type_code order by document_type_code)
     from druthion_test.document_sequence where legal_entity_id='aaaaaaaa-0000-4000-8000-000000000001')
      = array['AP_INVOICE','AP_PAYMENT','AR_INVOICE','AR_RECEIPT'],
    'D8 ⚠️ the sequences carry the canonical codes');
  perform pg_temp.ok((v_out->>'tax_pack') like 'BLOCKED%', 'D9 the tax pack reports itself blocked');
  perform pg_temp.ok(
    not exists (select 1 from druthion_test.code_value cv
                join druthion_test.code_list cl on cl.id=cv.code_list_id
                where cl.list_code='PAYMENT_METHOD' and cv.value_code in ('UPI','NEFT','RTGS','IMPS')),
    'D10 the US run seeded no India payment methods');
  perform pg_temp.ok(
    exists (select 1 from druthion_test.code_value cv
            join druthion_test.code_list cl on cl.id=cv.code_list_id
            where cl.list_code='PAYMENT_METHOD' and cv.value_code='ACH' and cv.country_id = 1),
    'D11 ACH is seeded and carries the US country id');
  perform pg_temp.ok(
    exists (select 1 from druthion_test.code_value cv
            join druthion_test.code_list cl on cl.id=cv.code_list_id
            where cl.list_code='PAYMENT_METHOD' and cv.value_code='WIRE' and cv.country_id is null),
    'D12 universal methods carry no country');
  perform pg_temp.ok(
    exists (select 1 from druthion_test.legal_entity_currency
            where legal_entity_id='aaaaaaaa-0000-4000-8000-000000000001'
              and currency_code='USD' and is_functional),
    'D13 the functional currency row matches legal_entity.functional_currency_code');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- E. IDEMPOTENT RERUN
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_before jsonb; v_out jsonb; v_coa uuid; v_accts int; v_after int;
begin
  select id into v_coa from druthion_test.chart_of_accounts
  where legal_entity_id='aaaaaaaa-0000-4000-8000-000000000001' and coa_code='SIMPLE-IT-CONSULTING';
  select count(*) into v_accts from druthion_test.account where chart_of_accounts_id=v_coa;

  -- A customer customisation that a rerun must not touch.
  update druthion_test.chart_of_accounts set coa_name='Our Renamed Chart' where id=v_coa;
  update druthion_test.account set status='INACTIVE' where chart_of_accounts_id=v_coa and account_code='6900';

  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid','11111111-1111-4111-8111-111111111111',true);
  v_out := druthion_test.fn_mfin_provision_simple_consulting('aaaaaaaa-0000-4000-8000-000000000001'::uuid, 'US');
  perform set_config('role','none',true);

  select count(*) into v_after from druthion_test.account where chart_of_accounts_id=v_coa;

  perform pg_temp.ok((v_out->>'accounts_created')::int = 0, 'E1 a rerun creates no account');
  perform pg_temp.ok((v_out->>'payment_terms_created')::int = 0, 'E2 a rerun creates no payment term');
  perform pg_temp.ok((v_out->>'service_items_created')::int = 0, 'E3 a rerun creates no service item');
  perform pg_temp.ok((v_out->>'code_values_created')::int = 0, 'E4 a rerun creates no code value');
  perform pg_temp.ok((v_out->>'document_sequences_created')::int = 0, 'E5 a rerun creates no sequence');
  perform pg_temp.ok(v_after = v_accts, 'E6 the account count is unchanged');
  perform pg_temp.ok(
    (select coa_name from druthion_test.chart_of_accounts where id=v_coa) = 'Our Renamed Chart',
    'E7 ⚠️ a customer''s renamed chart is not overwritten');
  perform pg_temp.ok(
    (select status from druthion_test.account where chart_of_accounts_id=v_coa and account_code='6900') = 'INACTIVE',
    'E8 ⚠️ an intentionally inactive account is not reactivated');
end $$;

-- ⚠️ THE STATE THE DRAFT COULD NEVER RECOVER FROM: the chart exists, some
--    accounts are missing. Its seeding lived inside `IF v_coa_id IS NULL`.
do $$
declare v_coa uuid; v_out jsonb;
begin
  select id into v_coa from druthion_test.chart_of_accounts
  where legal_entity_id='aaaaaaaa-0000-4000-8000-000000000001' and coa_code='SIMPLE-IT-CONSULTING';
  delete from druthion_test.service_item where chart_of_accounts_id=v_coa and item_code='TRN-DAY';
  delete from druthion_test.account where chart_of_accounts_id=v_coa and account_code='6600';

  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid','11111111-1111-4111-8111-111111111111',true);
  v_out := druthion_test.fn_mfin_provision_simple_consulting('aaaaaaaa-0000-4000-8000-000000000001'::uuid, 'US');
  perform set_config('role','none',true);

  perform pg_temp.ok((v_out->>'accounts_created')::int = 1, 'E9 ⚠️ a partially seeded chart is completed, not skipped');
  perform pg_temp.ok((v_out->>'service_items_created')::int = 1, 'E10 a missing service item is restored');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- F. COUNTRY LAYERING — US then IN, on the same organization
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_out jsonb;
begin
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid','11111111-1111-4111-8111-111111111111',true);
  v_out := druthion_test.fn_mfin_provision_simple_consulting('aaaaaaaa-0000-4000-8000-000000000001'::uuid, 'IN');
  perform set_config('role','none',true);

  perform pg_temp.ok((v_out->>'code_values_created')::int = 4, 'F1 the India pack adds exactly its four methods');
  perform pg_temp.ok(
    (select count(*) from druthion_test.code_value cv join druthion_test.code_list cl on cl.id=cv.code_list_id
     where cl.list_code='PAYMENT_METHOD' and cv.value_code='ACH') = 1,
    'F2 ⚠️ layering IN does not duplicate or remove the US pack');
  perform pg_temp.ok(
    (select count(*) from druthion_test.code_value cv join druthion_test.code_list cl on cl.id=cv.code_list_id
     where cl.list_code='PAYMENT_METHOD' and cv.country_id is null) = 4,
    'F3 the four universal methods are still there, once each');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- G. A SECOND LEGAL ENTITY — the cross-entity defect
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_out jsonb; v_coa_a uuid; v_coa_b uuid; v_bad int;
begin
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid','11111111-1111-4111-8111-111111111111',true);
  v_out := druthion_test.fn_mfin_provision_simple_consulting('bbbbbbbb-0000-4000-8000-000000000002'::uuid, 'IN');
  perform set_config('role','none',true);

  select id into v_coa_a from druthion_test.chart_of_accounts
   where legal_entity_id='aaaaaaaa-0000-4000-8000-000000000001' and coa_code='SIMPLE-IT-CONSULTING';
  select id into v_coa_b from druthion_test.chart_of_accounts
   where legal_entity_id='bbbbbbbb-0000-4000-8000-000000000002' and coa_code='SIMPLE-IT-CONSULTING';

  perform pg_temp.ok(v_coa_b is not null and v_coa_b <> v_coa_a, 'G1 the second entity gets its own chart');
  perform pg_temp.ok((v_out->>'service_items_created')::int = 12,
    'G2 ⚠️ the second entity gets its own twelve items (the draft gave it none)');
  perform pg_temp.ok((v_out->>'payment_terms_created')::int = 0,
    'G3 payment terms are organization-scoped and are not duplicated');

  select count(*) into v_bad
  from druthion_test.service_item si
  join druthion_test.account a on a.id = si.default_revenue_account_id
  where si.chart_of_accounts_id <> a.chart_of_accounts_id;
  perform pg_temp.ok(v_bad = 0, 'G4 ⚠️ no service item maps to another chart''s account');

  perform pg_temp.ok(
    exists (select 1 from druthion_test.legal_entity_currency
            where legal_entity_id='bbbbbbbb-0000-4000-8000-000000000002'
              and currency_code='INR' and is_functional),
    'G5 the second entity''s functional currency is its own, not the first''s');
end $$;

-- ⚠️ STRUCTURALLY IMPOSSIBLE, NOT MERELY UNTIDY. A direct attempt to map an
--    item at another chart's account must be refused by the database.
do $$
declare v_coa_b uuid; v_acct_a uuid; v_r text;
begin
  select id into v_coa_b from druthion_test.chart_of_accounts
   where legal_entity_id='bbbbbbbb-0000-4000-8000-000000000002' and coa_code='SIMPLE-IT-CONSULTING';
  select a.id into v_acct_a from druthion_test.account a
   join druthion_test.chart_of_accounts c on c.id=a.chart_of_accounts_id
   where c.legal_entity_id='aaaaaaaa-0000-4000-8000-000000000001' and a.account_code='4010';

  v_r := pg_temp.as_user('11111111-1111-4111-8111-111111111111', format($f$
    insert into druthion_test.service_item (chart_of_accounts_id, item_code, item_name,
      unit_code, billing_model_code, default_revenue_account_id, created_by, updated_by)
    values (%L,'CROSS','cross-entity item','HOUR','TM',%L,
      '11111111-1111-4111-8111-111111111111','11111111-1111-4111-8111-111111111111')$f$, v_coa_b, v_acct_a));
  perform pg_temp.ok(v_r like 'RAISED:%', 'G6 ⚠️ the database refuses a cross-chart account mapping');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- H. LEGAL ENTITY CURRENCY INVARIANTS
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_r text;
begin
  v_r := pg_temp.as_user('11111111-1111-4111-8111-111111111111', $f$
    insert into druthion_test.legal_entity_currency (legal_entity_id, currency_code, is_functional, created_by, updated_by)
    values ('aaaaaaaa-0000-4000-8000-000000000001','GBP',true,
            '11111111-1111-4111-8111-111111111111','11111111-1111-4111-8111-111111111111')$f$);
  perform pg_temp.ok(v_r like 'RAISED:%', 'H1 ⚠️ a second functional currency is refused');

  v_r := pg_temp.as_user('11111111-1111-4111-8111-111111111111', $f$
    insert into druthion_test.legal_entity_currency (legal_entity_id, currency_code, is_functional, created_by, updated_by)
    values ('bbbbbbbb-0000-4000-8000-000000000002','GBP',false,
            '11111111-1111-4111-8111-111111111111','11111111-1111-4111-8111-111111111111')$f$);
  perform pg_temp.ok(v_r = 'OK', 'H2 a non-functional currency is allowed');

  v_r := pg_temp.as_user('11111111-1111-4111-8111-111111111111', $f$
    update druthion_test.legal_entity_currency set status='INACTIVE'
    where legal_entity_id='aaaaaaaa-0000-4000-8000-000000000001' and is_functional$f$);
  perform pg_temp.ok(v_r like 'RAISED:%', 'H3 ⚠️ the functional currency cannot be deactivated');

  v_r := pg_temp.as_user('11111111-1111-4111-8111-111111111111', $f$
    update druthion_test.legal_entity_currency set is_functional = true
    where legal_entity_id='bbbbbbbb-0000-4000-8000-000000000002' and currency_code='GBP'$f$);
  perform pg_temp.ok(v_r like 'RAISED:%',
    'H4 ⚠️ a currency that disagrees with legal_entity.functional_currency_code cannot be made functional');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- I. TENANCY
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_r text; v_other bigint;
begin
  insert into druthion_test.organization (organization_name) values ('Other Co') returning organization_id into v_other;
  insert into druthion_test.legal_entity (id, organization_id, legal_entity_code, legal_name, country_id, functional_currency_code)
  values ('dddddddd-0000-4000-8000-000000000003', v_other, 'LE-X', 'Other Co Ltd', 1, 'USD');

  v_r := pg_temp.as_user('11111111-1111-4111-8111-111111111111',
    'select druthion_test.fn_mfin_provision_simple_consulting(''dddddddd-0000-4000-8000-000000000003''::uuid)');
  perform pg_temp.ok(v_r like '%another organization%',
    'I1 ⚠️ a caller cannot provision a legal entity in another tenant');

  v_r := pg_temp.as_user('11111111-1111-4111-8111-111111111111',
    'select druthion_test.fn_mfin_provision_simple_consulting(''eeeeeeee-0000-4000-8000-000000000009''::uuid)');
  perform pg_temp.ok(v_r like '%does not exist%', 'I2 an unknown legal entity is refused by name');

  v_r := pg_temp.as_user('11111111-1111-4111-8111-111111111111',
    'select druthion_test.fn_mfin_provision_simple_consulting(''aaaaaaaa-0000-4000-8000-000000000001''::uuid, ''ZZ'')');
  perform pg_temp.ok(v_r like '%not configured%', 'I3 an unknown country pack is refused, not silently skipped');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- J. RLS AND GRANTS ON THE NEW TABLES
-- ════════════════════════════════════════════════════════════════════════════
do $$
begin
  perform pg_temp.ok(
    (select relrowsecurity from pg_class where oid='druthion_test.service_item'::regclass),
    'J1 service_item has row security enabled');
  perform pg_temp.ok(
    (select relrowsecurity from pg_class where oid='druthion_test.legal_entity_currency'::regclass),
    'J2 legal_entity_currency has row security enabled');
  perform pg_temp.ok(
    (select count(*) from pg_policies where schemaname='druthion_test' and tablename='service_item') = 3,
    'J3 ⚠️ service_item has policies — RLS without policies is a table nobody can read');
  perform pg_temp.ok(
    (select count(*) from pg_policies where schemaname='druthion_test' and tablename='legal_entity_currency') = 3,
    'J4 legal_entity_currency has policies');
  perform pg_temp.ok(
    has_table_privilege('authenticated','druthion_test.service_item','select'),
    'J5 authenticated may read service_item');
  perform pg_temp.ok(
    not has_table_privilege('authenticated','druthion_test.service_item','delete'),
    'J6 nothing deletes master data');
  perform pg_temp.ok(
    not has_table_privilege('anon','druthion_test.service_item','select'),
    'J7 anon may not read it');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- K. DUE DATE — the model this batch does NOT change
-- ════════════════════════════════════════════════════════════════════════════
-- ⚠️ ASSERTED AS AN ABSENCE, ON PURPOSE. The draft's BEFORE INSERT trigger is
--    unreachable through the canonical RPCs, which raise on a null due date
--    before any INSERT runs. Derivation belongs in those RPCs and ships
--    separately; this proves the generic trigger was not smuggled in here.
do $$
begin
  perform pg_temp.ok(
    not exists (select 1 from pg_trigger t join pg_class c on c.oid=t.tgrelid
                join pg_namespace n on n.oid=c.relnamespace
                where n.nspname='druthion_test' and c.relname in ('ar_invoice','ap_invoice')
                  and not t.tgisinternal and t.tgname like '%due_date%'),
    'K1 ⚠️ no generic due-date trigger was added to the invoice tables');
  perform pg_temp.ok(
    (select count(*) from druthion_test.fn_mfin_oob_payment_term_spec() where due_days is null) = 0,
    'K2 every seeded payment term carries due_days, which is what derivation will read');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_fail int; v_total int; v_expected constant int := 67;
begin
  select count(*) filter (where not pass), count(*) into v_fail, v_total from pg_temp.t_result;
  raise notice '── % checks, % failed ──', v_total, v_fail;
  if v_total <> v_expected then
    raise exception 'Expected % checks, ran % — a check was skipped or deleted.', v_expected, v_total;
  end if;
  if v_fail > 0 then
    raise exception 'FAILED: %', (select string_agg(label, ' | ' order by seq) from pg_temp.t_result where not pass);
  end if;
  raise notice 'MFIN OOB suite: all % checks passed.', v_total;
end $$;
