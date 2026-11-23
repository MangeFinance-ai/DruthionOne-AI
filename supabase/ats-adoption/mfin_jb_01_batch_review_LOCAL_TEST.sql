-- LOCAL-ONLY behaviour test for mfin_jb_01_batch_review_PROPOSED.sql (JB-01).
-- ⚠️ NEVER run against the live project. It truncates mfin tables.
-- How it was run (2026-10-25): a throwaway local Postgres 16, this file's STUB section,
-- then the PROPOSED file (with its two md5 guards replaced by the stub functions' md5),
-- then the TEST section. Everything passed; the rollback and a re-apply also passed.
-- The stubs stand in for the real admin/auth/privilege helpers, so this proves the
-- batch-review LOGIC, not the real privilege resolution. The VERIFY file covers the live side.
-- ===================== STUB =====================
create role authenticated; create role anon;
create schema auth; create schema admin; create schema mfin;
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true),'')::uuid $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as $$ select false $$;
create function admin.fn_caller_organization_id() returns bigint language sql stable as $$ select 221::bigint $$;
create function admin.fn_display_name_for(uuid,bigint) returns text language sql stable as $$ select 'user-'||left($1::text,4) $$;
create table mfin.accounting_book(id uuid primary key, organization_id bigint, legal_entity_id uuid, book_code text, functional_currency_code text);
create table mfin.posting_batch(id uuid primary key default gen_random_uuid(), organization_id bigint, accounting_book_id uuid, batch_number text, batch_date date, source_module_code text, status_code text, posted_at timestamptz, posted_by uuid, status text);
create table mfin.posting_batch_review(id uuid primary key default gen_random_uuid(), batch_id uuid not null references mfin.posting_batch(id), organization_id bigint not null, outcome text not null check (outcome in ('REVIEWED','FLAGGED')), note text, rule_applied text not null, reviewed_by uuid not null, reviewed_at timestamptz not null default clock_timestamp(), constraint chk check (outcome<>'FLAGGED' or coalesce(btrim(note),'')<>''));
create table mfin.accounting_period(id uuid primary key, period_name text, start_date date, end_date date, status_code text, locked_at timestamptz);
create table mfin.journal_entry(id uuid primary key default gen_random_uuid(), organization_id bigint, accounting_book_id uuid, accounting_period_id uuid, posting_batch_id uuid, journal_number text, journal_date date, status text, created_by uuid);
create table mfin.journal_entry_line(id uuid primary key default gen_random_uuid(), journal_entry_id uuid, account_id uuid, debit_amount numeric, credit_amount numeric, status text);
create table mfin.bank_account(id uuid primary key default gen_random_uuid(), organization_id bigint, legal_entity_id uuid, account_code text, currency_code text, gl_account_id uuid, status text);
create function mfin.fn_mfin_read_org(text) returns bigint language sql stable as $$ select 221::bigint $$;
create function mfin.fn_mfin_write_org(text,text) returns bigint language sql stable as $$ select 221::bigint $$;
create function mfin.fn_mfin_has_privilege(bigint,text[],text) returns boolean language sql stable as $$ select current_setting('test.approve', true)='1' $$;
create function mfin.fn_mfin_review_posting_batch(uuid,text,text default null) returns uuid language sql as $$ select null::uuid $$;
create function mfin.fn_mfin_posting_batch_json(uuid) returns jsonb language sql as $$ select '{}'::jsonb $$;
-- ===================== TEST =====================
\set ON_ERROR_STOP on
truncate mfin.journal_entry_line, mfin.journal_entry, mfin.posting_batch_review, mfin.posting_batch, mfin.bank_account, mfin.accounting_period, mfin.accounting_book cascade;
-- ids
create temp table k as select
 gen_random_uuid() book, gen_random_uuid() ent, gen_random_uuid() bankgl, gen_random_uuid() other,
 gen_random_uuid() p_jan, gen_random_uuid() p_feb,
 gen_random_uuid() maker, gen_random_uuid() checker,
 gen_random_uuid() b_ok, gen_random_uuid() b_bad, gen_random_uuid() b_empty, gen_random_uuid() b_multi, gen_random_uuid() b_foreign;
insert into mfin.accounting_book select book, 221, ent, 'PRIMARY','USD' from k;
insert into mfin.accounting_period select p_jan,'Jan 2026','2026-01-01'::date,'2026-01-31'::date,'SOFT_CLOSED',null::timestamptz from k union all select p_feb,'Feb 2026','2026-02-01'::date,'2026-02-28'::date,'OPEN',null::timestamptz from k;
insert into mfin.bank_account(organization_id,legal_entity_id,account_code,currency_code,gl_account_id,status) select 221,ent,'BANK-1','USD',bankgl,'ACTIVE' from k;
insert into mfin.posting_batch(id,organization_id,accounting_book_id,batch_number,batch_date,source_module_code,status_code,status)
 select b_ok,221,book,'AR-20260210','2026-02-10'::date,'AR','POSTED','ACTIVE' from k
 union all select b_bad,221,book,'GL-20260211','2026-02-11','GL','POSTED','ACTIVE' from k
 union all select b_empty,221,book,'GL-20260212','2026-02-12','GL','POSTED','ACTIVE' from k
 union all select b_multi,221,book,'GL-20260131','2026-01-31','GL','POSTED','ACTIVE' from k
 union all select b_foreign,999,book,'X-1','2026-02-10','GL','POSTED','ACTIVE' from k;
-- helper to add a journal
create function pg_temp.j(p_batch uuid, p_num text, p_date date, p_period uuid, p_by uuid, p_dr numeric, p_cr numeric, p_acct uuid) returns void language plpgsql as $$
declare v_id uuid := gen_random_uuid(); v_book uuid; v_other uuid;
begin
  select book, other into v_book, v_other from k;
  insert into mfin.journal_entry(id,organization_id,accounting_book_id,accounting_period_id,posting_batch_id,journal_number,journal_date,status,created_by)
  values (v_id,221,v_book,p_period,p_batch,p_num,p_date,'ACTIVE',p_by);
  insert into mfin.journal_entry_line(journal_entry_id,account_id,debit_amount,credit_amount,status) values (v_id,p_acct,p_dr,0,'ACTIVE'),(v_id,v_other,0,p_cr,'ACTIVE');
end $$;
-- an older journal (other batch, none) giving the bank an opening of 500 before 2026-02-10
select pg_temp.j(null,'OPEN-1','2026-02-01',(select p_feb from k),(select maker from k),500,500,(select bankgl from k));
-- balanced batch: bank +1000 (dr bank 1000 / cr other 1000) and bank -300 (dr bank 0..: model as dr other 300 / cr bank 300)
select pg_temp.j((select b_ok from k),'J-1','2026-02-10',(select p_feb from k),(select maker from k),1000,1000,(select bankgl from k));
select pg_temp.j((select b_ok from k),'J-2','2026-02-10',(select p_feb from k),(select maker from k),300,300,(select other from k));
-- unbalanced batch (insert lines by hand)
with je as (insert into mfin.journal_entry(organization_id,accounting_book_id,accounting_period_id,posting_batch_id,journal_number,journal_date,status,created_by)
 select 221,book,p_feb,b_bad,'J-BAD','2026-02-11','ACTIVE',maker from k returning id)
insert into mfin.journal_entry_line(journal_entry_id,account_id,debit_amount,credit_amount,status)
 select id,(select bankgl from k),100,0,'ACTIVE' from je union all select id,(select other from k),0,90,'ACTIVE' from je;
-- multi-period batch (Jan + Feb journals)
select pg_temp.j((select b_multi from k),'J-M1','2026-01-31',(select p_jan from k),(select maker from k),50,50,(select other from k));
select pg_temp.j((select b_multi from k),'J-M2','2026-02-01',(select p_feb from k),(select maker from k),70,70,(select other from k));

create function pg_temp.expect_err(p_sql text, p_state text) returns void language plpgsql as $$
begin
  begin execute p_sql; exception when others then
    if sqlstate = p_state then return; end if;
    raise exception 'expected % but got % (%)', p_state, sqlstate, sqlerrm;
  end;
  raise exception 'expected error % but statement succeeded: %', p_state, p_sql;
end $$;

grant usage on schema mfin, admin, auth to authenticated;
create function pg_temp.as_user(p_uid uuid, p_approve text) returns void language sql as $$
  select set_config('test.uid', p_uid::text, false), set_config('test.approve', p_approve, false) $$;

do $$
declare s jsonb; r uuid; kk record;
begin
  select * into kk from k;
  perform pg_temp.as_user(kk.checker,'1');

  -- 1. summary of the balanced batch
  s := mfin.fn_mfin_batch_review_summary(kk.b_ok);
  assert (s->>'entryCount')::int = 2, 'entryCount';
  assert (s->>'totalDebit')::numeric = 1300 and (s->>'totalCredit')::numeric = 1300, 'totals';
  assert (s->>'difference')::numeric = 0, 'difference';
  assert (s->>'unbalancedJournalCount')::int = 0, 'unbalanced';
  assert (s->>'reviewState') = 'PREPARED', 'state prepared';
  assert (s->>'readyForReview')::boolean, 'ready';
  assert (s->>'mixedPeriods')::boolean = false, 'single period';
  assert (s->>'periodsClosed')::boolean = false, 'feb is OPEN';
  -- bank: opening 500 (before 2026-02-10), activity +1000, closing 1500
  assert (s->>'bankOpening')::numeric = 500, 'bank opening '||(s->>'bankOpening');
  assert (s->>'bankActivity')::numeric = 1000, 'bank activity '||(s->>'bankActivity');
  assert (s->>'bankClosing')::numeric = 1500, 'bank closing';
  assert (s->>'callerCanApprove')::boolean, 'approver';
  assert (s->>'callerCreatedEveryJournal')::boolean = false, 'checker created none';

  -- 2. maker cannot review own batch
  perform pg_temp.as_user(kk.maker,'1');
  perform pg_temp.expect_err(format('select mfin.fn_mfin_review_posting_batch(%L,%L,null)', kk.b_ok,'REVIEWED'),'42501');
  assert (mfin.fn_mfin_batch_review_summary(kk.b_ok)->>'callerCreatedEveryJournal')::boolean, 'maker flagged as sole creator';

  -- 3. checker reviews; second REVIEWED refused; state reflects it
  perform pg_temp.as_user(kk.checker,'1');
  r := mfin.fn_mfin_review_posting_batch(kk.b_ok,'reviewed',null);
  assert r is not null, 'review id';
  perform pg_temp.expect_err(format('select mfin.fn_mfin_review_posting_batch(%L,%L,null)', kk.b_ok,'REVIEWED'),'23505');
  s := mfin.fn_mfin_batch_review_summary(kk.b_ok);
  assert s->>'reviewState' = 'REVIEWED', 'state reviewed';
  assert jsonb_array_length(s->'reviews') = 1, 'one review';
  -- a later flag supersedes, and a re-review after the flag is allowed
  perform mfin.fn_mfin_review_posting_batch(kk.b_ok,'FLAGGED','question on J-2');
  assert mfin.fn_mfin_batch_review_summary(kk.b_ok)->>'reviewState' = 'FLAGGED', 'flag supersedes';
  perform mfin.fn_mfin_review_posting_batch(kk.b_ok,'REVIEWED',null);
  assert mfin.fn_mfin_batch_review_summary(kk.b_ok)->>'reviewState' = 'REVIEWED', 're-review after flag';

  -- 4. unbalanced batch
  s := mfin.fn_mfin_batch_review_summary(kk.b_bad);
  assert (s->>'unbalancedJournalCount')::int = 1 and (s->>'difference')::numeric = 10, 'bad totals';
  assert not (s->>'readyForReview')::boolean, 'bad not ready';
  assert jsonb_array_length(s->'blockers') = 2, 'two blockers';
  perform pg_temp.expect_err(format('select mfin.fn_mfin_review_posting_batch(%L,%L,null)', kk.b_bad,'REVIEWED'),'23514');
  perform pg_temp.expect_err(format('select mfin.fn_mfin_review_posting_batch(%L,%L,null)', kk.b_bad,'FLAGGED'),'22004');
EXCEPTION WHEN others THEN
  raise;
end $$;

do $$
declare s jsonb; kk record; n int; j jsonb;
begin
  select * into kk from k;
  perform pg_temp.as_user(kk.checker,'1');

  -- flag the bad batch with a note: allowed, and it is the current state
  perform mfin.fn_mfin_review_posting_batch(kk.b_bad,'FLAGGED','J-BAD is out by 10');
  assert mfin.fn_mfin_batch_review_summary(kk.b_bad)->>'reviewState' = 'FLAGGED', 'bad flagged';
  -- still cannot be marked reviewed after flagging
  perform pg_temp.expect_err(format('select mfin.fn_mfin_review_posting_batch(%L,%L,null)', kk.b_bad,'REVIEWED'),'23514');

  -- empty batch: nothing to review, but flagging is allowed
  s := mfin.fn_mfin_batch_review_summary(kk.b_empty);
  assert (s->>'entryCount')::int = 0 and not (s->>'readyForReview')::boolean, 'empty not ready';
  perform pg_temp.expect_err(format('select mfin.fn_mfin_review_posting_batch(%L,%L,null)', kk.b_empty,'REVIEWED'),'23514');

  -- multi-period batch: two periods listed, mixed, each balanced; Jan soft-closed, Feb open => not closed
  s := mfin.fn_mfin_batch_review_summary(kk.b_multi);
  assert (s->>'periodCount')::int = 2 and (s->>'mixedPeriods')::boolean, 'mixed periods';
  assert (s->'periods'->0->>'periodName') = 'Jan 2026' and (s->'periods'->0->>'difference')::numeric = 0, 'jan period';
  assert (s->'periods'->1->>'entryCount')::int = 1, 'feb period';
  assert (s->>'periodsClosed')::boolean = false, 'one open period => not closed';
  assert (s->>'readyForReview')::boolean, 'balanced multi-period is reviewable';
  -- bank opening for the multi batch uses its EARLIEST journal date (2026-01-31): nothing before => 0
  assert (s->>'bankOpening')::numeric = 0, 'multi opening';
  -- close Feb and re-check periodsClosed
  update mfin.accounting_period set status_code='SOFT_CLOSED' where id = kk.p_feb;
  assert (mfin.fn_mfin_batch_review_summary(kk.b_multi)->>'periodsClosed')::boolean, 'all periods closed';
  update mfin.accounting_period set status_code='OPEN' where id = kk.p_feb;

  -- another organization's batch looks like a missing one; review refused
  assert mfin.fn_mfin_batch_review_summary(kk.b_foreign) is null, 'foreign summary null';
  perform pg_temp.expect_err(format('select mfin.fn_mfin_review_posting_batch(%L,%L,null)', kk.b_foreign,'REVIEWED'),'42501');
  -- unknown batch
  assert mfin.fn_mfin_batch_review_summary(gen_random_uuid()) is null, 'unknown null';

  -- bad outcome
  perform pg_temp.expect_err(format('select mfin.fn_mfin_review_posting_batch(%L,%L,null)', kk.b_ok,'APPROVED'),'22023');

  -- batch JSON: old keys intact, new keys present
  j := mfin.fn_mfin_posting_batch_json(kk.b_bad);
  assert j ? 'batchNumber' and j ? 'accountingBookLabel' and j ? 'totalDebit' and j ? 'totalCredit' and j ? 'entryCount', 'old keys';
  assert (j->>'difference')::numeric = 10 and j->>'reviewState' = 'FLAGGED', 'new keys '||j::text;
  assert (mfin.fn_mfin_posting_batch_json(kk.b_empty)->>'reviewState') = 'PREPARED', 'unreviewed batch is PREPARED';
end $$;
