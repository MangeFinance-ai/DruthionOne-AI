-- PROPOSED -- NOT APPLIED.
-- File 76: payroll posting to the ledger (accrual journal), preview, reversal, exclusions, integration errors, and the edit lock on a posted run.
-- Ledger version 20261119076000 (name payroll_ledger_posting). Apply AFTER file 75 (20261119075000), which is after 74 and 73.
-- Creates:  mfin.payroll_run_posting, mfin.payroll_posting_line, mfin.payroll_run_posting_exclusion (function-only: RLS on, restrictive policies, NO grants).
--           mfin.v_payroll_effective_deduction (view, security_invoker, no grants): the effective statutory code, never written back to a line.
--           Internal (no grant): fn_mfin_payroll_build_lines(uuid), fn_mfin_payroll_post_check(uuid,date,text), two immutability trigger functions.
--           User functions (interface MFIN_PAYROLL_POSTING): fn_mfin_payroll_post_preview(uuid,date,boolean) READ; fn_mfin_payroll_integration_errors(bigint,date) READ;
--             fn_mfin_payroll_post_run(uuid,date,text) APPROVE; fn_mfin_payroll_exclude_run(uuid,text) APPROVE; fn_mfin_payroll_reverse_posting(uuid,date,text) DELETE.
--           fn_mfin_payroll_run_is_posted(uuid): the ONE function here granted to authenticated (the lock trigger runs as the caller). It returns a boolean only.
-- Replaces (same signature, SECURITY INVOKER, no SET, as live): wfo.check_payslip_lock()  md5(prosrc) before 002bb24c25970765a1390661a649316d. It adds: lines of a run that is posted cannot be inserted, changed or deleted.
-- The ledger helpers are CALLED, never changed (md5 baselines re-checked in the preflight): fn_mfin_batch_for, fn_mfin_period_for_date, fn_mfin_reverse_journal, fn_mfin_read_org, fn_mfin_write_org.
-- Error codes: 28000 session, 42501 permission or wrong organization, P0002 not found, 23514 rule violated (all problems are listed in one message), 23505 duplicate.
-- IMPORTANT: the interface MFIN_PAYROLL_POSTING does not exist yet. The five user functions check it, so they refuse EVERYONE (42501) until file 82 adds the interface row and the owner grants it. That is fail-closed by design.
-- Rules of posting (spec section 7.2): earnings Dr salary expense; employee deductions Cr liability by statutory code, Cr advances/loans receivable, Cr other payable;
--   employer-borne: Dr employer tax expense (code) or employer benefit expense (no code) with a matching Cr; net pay Cr payroll payable. Zero lines are skipped. Built from payslip LINES, never run totals.
--   A statutory line with no effective code BLOCKS posting. Every missing account mapping is listed once. No default account is ever used.
--   Posting date defaults to the last day of the payroll period (Q1); another date needs a reason and cannot precede the period. The period must be OPEN (the ledger's own helper raises otherwise).
--   One ACCRUAL journal per run (partial unique index + advisory lock); a second call returns the same posting with already_posted = true.
--   Reversal: only while the run is 'processing' (approved, not published). Payments (file 77) will add their own check.
-- Not edited: any journal table or trigger, posting_batch, account, the AR/AP posting, the bank reconciliation.
-- Rollback: rollbacks/76_payroll_ledger_posting_PROPOSED_rollback.sql. It REFUSES while any payroll posting row exists (a posted journal is never deleted; reverse it first, then the rollback is allowed only if you also accept the reversal journals staying in the ledger: it still refuses).
begin;
do $preflight$
declare v_bad text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261119076000') then
    raise exception 'PAY76_DRIFT: file 76 is already applied. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119076000') then
    raise exception 'PAY76_DRIFT: a newer migration is applied; re-baseline this file first. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119075000') then
    raise exception 'PAY76_DRIFT: file 75 (payroll_employer_cost) is not applied. Apply files 73, 74 and 75 first. Nothing was changed.';
  end if;
  if to_regclass('mfin.payroll_run_posting') is not null or to_regclass('mfin.payroll_posting_line') is not null or to_regclass('mfin.payroll_run_posting_exclusion') is not null
     or to_regclass('mfin.v_payroll_effective_deduction') is not null then
    raise exception 'PAY76_DRIFT: one of the new tables or the view already exists. Nothing was changed.';
  end if;
  if exists (select 1 from pg_proc where pronamespace = 'mfin'::regnamespace and proname in ('fn_mfin_payroll_build_lines','fn_mfin_payroll_post_check','fn_mfin_payroll_post_preview','fn_mfin_payroll_post_run','fn_mfin_payroll_reverse_posting','fn_mfin_payroll_exclude_run','fn_mfin_payroll_integration_errors','fn_mfin_payroll_run_is_posted','fn_mfin_guard_payroll_posting_line','fn_mfin_guard_payroll_run_posting')) then
    raise exception 'PAY76_DRIFT: one of the new functions already exists. Nothing was changed.';
  end if;
  if to_regclass('mfin.payroll_account_role') is null or to_regclass('mfin.payroll_account_map') is null or to_regprocedure('mfin.fn_mfin_payroll_account_refusal(uuid,uuid,text)') is null then
    raise exception 'PAY76_DRIFT: file 73 objects are missing. Nothing was changed.';
  end if;
  select string_agg(b.s || '.' || b.fn, ', ') into v_bad
  from (values ('mfin','fn_mfin_batch_for','4478b138e8859acb2c241aa82b6c6e49'),('mfin','fn_mfin_period_for_date','1c4ce54743d74fda706115b4923ef31b'),('mfin','fn_mfin_reverse_journal','a82fe1b8f22d1a511543ca7f77f57dc4'),('mfin','fn_mfin_read_org','ab77c039de21deccbfc31caf286c6542'),('mfin','fn_mfin_write_org','3bae21ac1f73247acd8586e116ba0db9'),('mfin','fn_mfin_guard_journal_entry_immutable','424ffa4ebd2fa14330f0da59c1954ab0'),('wfo','check_payslip_lock','002bb24c25970765a1390661a649316d')) as b(s, fn, expected)
  where (select count(*) from pg_proc p where p.pronamespace = b.s::regnamespace and p.proname = b.fn) <> 1
     or (select md5(p.prosrc) from pg_proc p where p.pronamespace = b.s::regnamespace and p.proname = b.fn) is distinct from b.expected;
  if v_bad is not null then
    raise exception 'PAY76_DRIFT: % has changed since the baseline (or is missing or overloaded). Re-read it and re-baseline this file. Nothing was changed.', v_bad;
  end if;
  if (select prosecdef from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'check_payslip_lock') then
    raise exception 'PAY76_DRIFT: wfo.check_payslip_lock is now SECURITY DEFINER; it must stay SECURITY INVOKER with no SET. Nothing was changed.';
  end if;
  select string_agg(x.t || '.' || x.c, ', ') into v_bad
  from (values ('wfo.wfo_payslip_earning','earning_id'), ('wfo.wfo_payslip_deduction','deduction_id'), ('wfo.wfo_payslip_deduction','borne_by'), ('wfo.wfo_payslip_deduction','is_statutory'),
               ('wfo.wfo_payslip_deduction','statutory_code'), ('wfo.wfo_payslip_deduction','config_id'), ('wfo.wfo_payroll_component_config','statutory_code'), ('wfo.wfo_payroll_component_config','config_id'),
               ('wfo.wfo_payslip','run_id'), ('wfo.wfo_payslip','legal_entity_uuid'), ('wfo.wfo_payslip','net_pay'), ('wfo.wfo_payslip','gross_pay'), ('wfo.wfo_payslip','status'),
               ('wfo.wfo_payroll_run','legal_entity_uuid'), ('wfo.wfo_payroll_run','period_start'), ('wfo.wfo_payroll_run','period_end'), ('wfo.wfo_payroll_run','payroll_month'), ('wfo.wfo_payroll_run','currency_code'),
               ('mfin.journal_entry','source_document_type'), ('mfin.journal_entry','reversal_journal_entry_id'), ('mfin.journal_entry','posting_batch_id'), ('mfin.journal_entry_line','line_number'),
               ('mfin.accounting_book','functional_currency_code'), ('mfin.accounting_period','period_name'), ('mfin.legal_entity','functional_currency_code')) as x(t, c)
  where not exists (select 1 from information_schema.columns k where k.table_schema = split_part(x.t, '.', 1) and k.table_name = split_part(x.t, '.', 2) and k.column_name = x.c);
  if v_bad is not null then
    raise exception 'PAY76_DRIFT: expected column(s) not found: %. Nothing was changed.', v_bad;
  end if;
  if exists (select 1 from mfin.journal_entry where source_document_type = 'PAYROLL_RUN') then
    raise exception 'PAY76_DRIFT: journals with source PAYROLL_RUN already exist; this file expects none. Nothing was changed.';
  end if;
end $preflight$;

-- ───────────────────────────── tables (function-only: no grants, RLS on) ─────────────────────────────
create table mfin.payroll_run_posting (
  id                 uuid primary key default gen_random_uuid(),
  organization_id    bigint not null references admin.organization(organization_id),
  legal_entity_id    uuid   not null references mfin.legal_entity(id),
  run_id             uuid   not null references wfo.wfo_payroll_run(run_id),
  kind               text   not null default 'ACCRUAL' check (kind in ('ACCRUAL')),
  journal_entry_id   uuid   not null references mfin.journal_entry(id),
  status             text   not null default 'POSTED' check (status in ('POSTED','REVERSED')),
  posting_date       date   not null,
  date_reason        text,
  currency_code      text   not null check (currency_code ~ '^[A-Z]{3}$'),
  total_debit        numeric not null,
  total_credit       numeric not null,
  line_count         integer not null,
  source_hash        text   not null,
  posted_by          uuid   not null,
  posted_at          timestamptz not null default now(),
  reversed_by        uuid,
  reversed_at        timestamptz,
  reversal_reason    text,
  check (total_debit = total_credit)
);
create unique index payroll_run_posting_active_uq on mfin.payroll_run_posting (run_id, kind) where status = 'POSTED';
create index payroll_run_posting_org_ix on mfin.payroll_run_posting (organization_id, run_id);

create table mfin.payroll_posting_line (
  id                    uuid primary key default gen_random_uuid(),
  posting_id            uuid not null references mfin.payroll_run_posting(id),
  journal_entry_line_id uuid references mfin.journal_entry_line(id),
  line_role             text not null references mfin.payroll_account_role(role_code),
  statutory_code        text,
  deduction_type        text,
  account_id            uuid not null references mfin.account(id),
  payslip_id            uuid references wfo.wfo_payslip(payslip_id),
  employee_id           uuid references wfo.wfo_employee(employee_id),
  source_kind           text not null check (source_kind in ('EARNING','DEDUCTION','NET')),
  source_line_id        uuid,
  debit_amount          numeric not null default 0 check (debit_amount  >= 0),
  credit_amount         numeric not null default 0 check (credit_amount >= 0)
);
create index payroll_posting_line_posting_ix on mfin.payroll_posting_line (posting_id);

create table mfin.payroll_run_posting_exclusion (
  run_id          uuid primary key references wfo.wfo_payroll_run(run_id),
  organization_id bigint not null references admin.organization(organization_id),
  reason          text   not null check (btrim(reason) <> ''),
  excluded_by     uuid   not null,
  excluded_at     timestamptz not null default now()
);

alter table mfin.payroll_run_posting           enable row level security;
alter table mfin.payroll_posting_line          enable row level security;
alter table mfin.payroll_run_posting_exclusion enable row level security;
create policy must_change_password_guard on mfin.payroll_run_posting as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy must_change_password_guard on mfin.payroll_posting_line as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy must_change_password_guard on mfin.payroll_run_posting_exclusion as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy active_organization_only on mfin.payroll_run_posting as restrictive for all to authenticated
  using (organization_id = (select admin.fn_caller_organization_id())) with check (organization_id = (select admin.fn_caller_organization_id()));
create policy active_organization_only on mfin.payroll_run_posting_exclusion as restrictive for all to authenticated
  using (organization_id = (select admin.fn_caller_organization_id())) with check (organization_id = (select admin.fn_caller_organization_id()));
-- NO grant to anon or authenticated on any of the three tables (spec hard rule 19).

-- ───────────────────────────── immutability triggers ─────────────────────────────
create function mfin.fn_mfin_guard_payroll_posting_line() returns trigger
language plpgsql security definer set search_path = mfin, admin, wfo, pg_temp as $f$
begin
  raise exception 'A payroll posting detail line is never changed or deleted. Reverse the posting instead.' using errcode = '23514';
end
$f$;
revoke all on function mfin.fn_mfin_guard_payroll_posting_line() from public, anon, authenticated;
create trigger trg_mfin_guard_payroll_posting_line before update or delete on mfin.payroll_posting_line
  for each row execute function mfin.fn_mfin_guard_payroll_posting_line();

create function mfin.fn_mfin_guard_payroll_run_posting() returns trigger
language plpgsql security definer set search_path = mfin, admin, wfo, pg_temp as $f$
begin
  if tg_op = 'DELETE' then
    raise exception 'A payroll posting record is never deleted. Reverse the posting instead.' using errcode = '23514';
  end if;
  if old.status = 'POSTED' and new.status = 'REVERSED'
     and new.reversed_by is not null and new.reversed_at is not null and nullif(btrim(new.reversal_reason), '') is not null
     and new.id is not distinct from old.id and new.organization_id is not distinct from old.organization_id
     and new.legal_entity_id is not distinct from old.legal_entity_id and new.run_id is not distinct from old.run_id
     and new.kind is not distinct from old.kind and new.journal_entry_id is not distinct from old.journal_entry_id
     and new.posting_date is not distinct from old.posting_date and new.date_reason is not distinct from old.date_reason
     and new.currency_code is not distinct from old.currency_code and new.total_debit is not distinct from old.total_debit
     and new.total_credit is not distinct from old.total_credit and new.line_count is not distinct from old.line_count
     and new.source_hash is not distinct from old.source_hash and new.posted_by is not distinct from old.posted_by
     and new.posted_at is not distinct from old.posted_at then
    return new;
  end if;
  raise exception 'A payroll posting record cannot be edited. The only change allowed is reversing it, with a reason.' using errcode = '23514';
end
$f$;
revoke all on function mfin.fn_mfin_guard_payroll_run_posting() from public, anon, authenticated;
create trigger trg_mfin_guard_payroll_run_posting before update or delete on mfin.payroll_run_posting
  for each row execute function mfin.fn_mfin_guard_payroll_run_posting();

-- ───────────────────────────── the effective statutory code (a view; never written back) ─────────────────────────────
create view mfin.v_payroll_effective_deduction with (security_invoker = true) as
select d.deduction_id, d.payslip_id, d.organization_id, d.config_id, d.deduction_type, d.component_label, d.amount, d.currency_code,
       d.borne_by, d.is_statutory, d.statutory_code as line_statutory_code,
       coalesce(nullif(btrim(d.statutory_code), ''), nullif(btrim(c.statutory_code), '')) as effective_statutory_code,
       (nullif(btrim(d.statutory_code), '') is null and nullif(btrim(c.statutory_code), '') is not null) as code_inferred
from wfo.wfo_payslip_deduction d
left join wfo.wfo_payroll_component_config c on c.config_id = d.config_id;
revoke all on mfin.v_payroll_effective_deduction from public, anon, authenticated;

-- ───────────────────────────── trigger helper (the one function here granted to authenticated) ─────────────────────────────
create function mfin.fn_mfin_payroll_run_is_posted(p_run_id uuid) returns boolean
language sql stable security definer set search_path = mfin, pg_temp as $f$
  select exists (select 1 from mfin.payroll_run_posting p where p.run_id = p_run_id and p.status = 'POSTED')
$f$;
revoke all on function mfin.fn_mfin_payroll_run_is_posted(uuid) from public, anon;
grant execute on function mfin.fn_mfin_payroll_run_is_posted(uuid) to authenticated;

-- ───────────────────────────── the single builder of lines and errors (preview and post both call it) ─────────────────────────────
create function mfin.fn_mfin_payroll_build_lines(p_run_id uuid) returns jsonb
language plpgsql stable security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare
  v_run wfo.wfo_payroll_run; v_le uuid; v_errors jsonb := '[]'::jsonb; v_detail jsonb; v_lines jsonb;
  v_txt text; v_n integer; v_dr numeric; v_cr numeric; r record;
begin
  select * into v_run from wfo.wfo_payroll_run where run_id = p_run_id;
  if not found then raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002'; end if;
  v_le := v_run.legal_entity_uuid;

  -- Every journal row, from the payslip LINES (never from run totals), before accounts are resolved.
  with pl as (select p.payslip_id, p.employee_id from wfo.wfo_payslip p where p.run_id = p_run_id),
  earn as (select e.payslip_id, pl.employee_id, e.earning_id as line_id, e.amount
           from wfo.wfo_payslip_earning e join pl on pl.payslip_id = e.payslip_id where e.amount <> 0),
  ded as (select d.payslip_id, pl.employee_id, d.deduction_id as line_id, d.amount, d.borne_by, d.deduction_type, d.is_statutory,
                 d.effective_statutory_code as code
          from mfin.v_payroll_effective_deduction d join pl on pl.payslip_id = d.payslip_id where d.amount <> 0),
  net as (select pl.payslip_id, pl.employee_id,
                 coalesce((select sum(e.amount) from wfo.wfo_payslip_earning e where e.payslip_id = pl.payslip_id), 0)
               - coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = pl.payslip_id and d.borne_by = 'employee'), 0) as amount
          from pl),
  rws as (
    select 'SALARY_EXPENSE'::text as role_code, null::text as statutory_code, null::text as deduction_type, payslip_id, employee_id, 'EARNING'::text as source_kind, line_id, amount, 'D'::text as nature from earn
    union all
    select case when code is not null then 'STATUTORY_LIABILITY' when deduction_type in ('advance', 'loan') then 'EMPLOYEE_RECOVERY_RECEIVABLE' else 'PAYROLL_OTHER_PAYABLE' end,
           code, case when code is null then deduction_type end, payslip_id, employee_id, 'DEDUCTION', line_id, amount, 'C'
      from ded where borne_by = 'employee' and (code is not null or not is_statutory)
    union all
    select 'EMPLOYER_TAX_EXPENSE', null, null, payslip_id, employee_id, 'DEDUCTION', line_id, amount, 'D' from ded where borne_by = 'employer' and code is not null
    union all
    select 'STATUTORY_LIABILITY', code, null, payslip_id, employee_id, 'DEDUCTION', line_id, amount, 'C' from ded where borne_by = 'employer' and code is not null
    union all
    select 'EMPLOYER_BENEFIT_EXPENSE', null, null, payslip_id, employee_id, 'DEDUCTION', line_id, amount, 'D' from ded where borne_by = 'employer' and code is null and not is_statutory
    union all
    select 'PAYROLL_OTHER_PAYABLE', null, deduction_type, payslip_id, employee_id, 'DEDUCTION', line_id, amount, 'C' from ded where borne_by = 'employer' and code is null and not is_statutory
    union all
    select 'PAYROLL_PAYABLE', null, null, payslip_id, employee_id, 'NET', null::uuid, amount, 'C' from net where amount <> 0
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'role_code', w.role_code, 'statutory_code', w.statutory_code, 'deduction_type', w.deduction_type,
      'payslip_id', w.payslip_id, 'employee_id', w.employee_id, 'source_kind', w.source_kind, 'source_line_id', w.line_id,
      'debit',  case when w.nature = 'D' then greatest(w.amount, 0) else greatest(-w.amount, 0) end,
      'credit', case when w.nature = 'C' then greatest(w.amount, 0) else greatest(-w.amount, 0) end,
      'account_id', m.account_id) order by w.role_code, w.statutory_code nulls first, w.deduction_type nulls first, w.payslip_id, w.source_kind, w.line_id nulls last), '[]'::jsonb)
    into v_detail
  from rws w
  left join mfin.payroll_account_map m on v_le is not null and m.legal_entity_id = v_le and m.status = 'ACTIVE' and m.role_code = w.role_code
       and coalesce(m.statutory_code, '') = coalesce(w.statutory_code, '') and coalesce(m.deduction_type, '') = coalesce(w.deduction_type, '');

  -- E1: a statutory deduction line with no code, on the line or on its configuration row.
  select count(*), string_agg(distinct x.deduction_type, ', ' order by x.deduction_type) into v_n, v_txt
  from mfin.v_payroll_effective_deduction x join wfo.wfo_payslip p on p.payslip_id = x.payslip_id
  where p.run_id = p_run_id and x.amount <> 0 and x.is_statutory and x.effective_statutory_code is null;
  if v_n > 0 then
    v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'STATUTORY_CODE_MISSING', 'message',
      v_n || case when v_n = 1 then ' statutory deduction line has' else ' statutory deduction lines have' end || ' no statutory code (type: ' || v_txt || '). Tag the line with a code in Payroll setup, then post.'));
  end if;

  -- E2: amounts must be whole cents (the journal is built to the cent and must balance).
  select count(*) into v_n from (
    select e.amount from wfo.wfo_payslip_earning e join wfo.wfo_payslip p on p.payslip_id = e.payslip_id where p.run_id = p_run_id
    union all select d.amount from wfo.wfo_payslip_deduction d join wfo.wfo_payslip p on p.payslip_id = d.payslip_id where p.run_id = p_run_id) a
  where a.amount <> round(a.amount, 2);
  if v_n > 0 then
    v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'AMOUNT_PRECISION', 'message',
      v_n || ' payslip line(s) have more than two decimals. Correct them to whole cents, then post.'));
  end if;

  -- E3: payslip totals must equal their lines.
  select count(*) into v_n from wfo.wfo_payslip p
  where p.run_id = p_run_id and (
    p.gross_pay is distinct from coalesce((select sum(e.amount) from wfo.wfo_payslip_earning e where e.payslip_id = p.payslip_id), 0)
    or p.net_pay is distinct from coalesce((select sum(e.amount) from wfo.wfo_payslip_earning e where e.payslip_id = p.payslip_id), 0)
                                  - coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.borne_by = 'employee'), 0));
  if v_n > 0 then
    v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'PAYSLIP_TOTALS_STALE', 'message',
      'Payslip totals are out of date for ' || v_n || ' payslip(s); open the payslip and save it.'));
  end if;

  -- E4: every (role, key) needs an account. All missing ones are listed once.
  if v_le is not null then
    select string_agg(distinct x.role_code || coalesce(' ' || x.statutory_code, '') || coalesce(' ' || x.deduction_type, ''), ', ' order by x.role_code || coalesce(' ' || x.statutory_code, '') || coalesce(' ' || x.deduction_type, ''))
      into v_txt
    from jsonb_to_recordset(v_detail) as x(role_code text, statutory_code text, deduction_type text, account_id uuid) where x.account_id is null;
    if v_txt is not null then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'MAPPING_MISSING', 'message',
        'No ledger account is mapped for: ' || v_txt || '. Map them in Payroll setup, Ledger accounts, then post.'));
    end if;
    -- E5: the mapped account must still be acceptable today.
    for r in select distinct x.role_code, x.account_id from jsonb_to_recordset(v_detail) as x(role_code text, account_id uuid) where x.account_id is not null order by 1, 2 loop
      v_txt := mfin.fn_mfin_payroll_account_refusal(r.account_id, v_le, r.role_code);
      if v_txt is not null then
        v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'ACCOUNT_REFUSED', 'message', v_txt));
      end if;
    end loop;
  end if;

  -- The ledger lines: one per (role, key, account), debit lines first, netted.
  select coalesce(jsonb_agg(jsonb_build_object(
      'role_code', g.role_code, 'statutory_code', g.statutory_code, 'deduction_type', g.deduction_type, 'account_id', g.account_id,
      'account_code', a.account_code, 'account_name', a.account_name,
      'description', ro.role_name || coalesce(' (' || coalesce(g.statutory_code, g.deduction_type) || ')', ''),
      'debit', case when g.dr > g.cr then g.dr - g.cr else 0 end, 'credit', case when g.cr > g.dr then g.cr - g.dr else 0 end)
      order by (case when g.dr > g.cr then 0 else 1 end), ro.display_order, g.statutory_code nulls first, g.deduction_type nulls first, a.account_code), '[]'::jsonb)
    into v_lines
  from (select x.role_code, x.statutory_code, x.deduction_type, x.account_id, sum(x.debit) as dr, sum(x.credit) as cr
        from jsonb_to_recordset(v_detail) as x(role_code text, statutory_code text, deduction_type text, account_id uuid, debit numeric, credit numeric)
        where x.account_id is not null group by 1, 2, 3, 4 having sum(x.debit) <> sum(x.credit)) g
  join mfin.payroll_account_role ro on ro.role_code = g.role_code
  join mfin.account a on a.id = g.account_id;

  select coalesce(sum((x ->> 'debit')::numeric), 0), coalesce(sum((x ->> 'credit')::numeric), 0), count(*)
    into v_dr, v_cr, v_n from jsonb_array_elements(v_lines) x;
  -- Balance is only meaningful when nothing is unmapped (a missing account is already an error above).
  if v_dr <> v_cr and jsonb_array_length(v_errors) = 0 then
    v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'UNBALANCED', 'message',
      'Internal: the journal does not balance (debit ' || v_dr || ', credit ' || v_cr || '). Nothing was posted.'));
  end if;
  return jsonb_build_object('errors', v_errors, 'lines', v_lines, 'detail', v_detail, 'total_debit', v_dr, 'total_credit', v_cr, 'line_count', v_n);
end
$f$;
revoke all on function mfin.fn_mfin_payroll_build_lines(uuid) from public, anon, authenticated;

-- ───────────────────────────── header checks (never raises for a rule; returns every problem) ─────────────────────────────
create function mfin.fn_mfin_payroll_post_check(p_run_id uuid, p_posting_date date, p_reason text) returns jsonb
language plpgsql stable security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare
  v_run wfo.wfo_payroll_run; v_errors jsonb := '[]'::jsonb; v_le mfin.legal_entity; v_book mfin.accounting_book; v_nbooks integer;
  v_date date; v_n integer; v_ex text; v_ccy text;
begin
  select * into v_run from wfo.wfo_payroll_run where run_id = p_run_id;
  if not found then raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002'; end if;
  if v_run.status not in ('processing', 'processed', 'paid') then
    v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'RUN_NOT_APPROVED', 'message', 'Approve the run before posting it.'));
  end if;
  select e.reason into v_ex from mfin.payroll_run_posting_exclusion e where e.run_id = p_run_id;
  if v_ex is not null then
    v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'RUN_EXCLUDED', 'message', 'This run is excluded from the ledger: ' || v_ex || '.'));
  end if;
  select count(*), count(*) filter (where status = 'draft') into v_n, v_nbooks from wfo.wfo_payslip where run_id = p_run_id;
  if v_n = 0 then
    v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'NO_PAYSLIPS', 'message', 'The run has no payslips.'));
  elsif v_nbooks > 0 then
    v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'PAYSLIP_DRAFT', 'message', v_nbooks || ' payslip(s) are still in draft. Approve the run first.'));
  end if;

  if v_run.legal_entity_uuid is null then
    v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'NO_ENTITY', 'message', 'This run has no legal entity. Cancel it and generate it again for a legal entity.'));
  else
    select * into v_le from mfin.legal_entity where id = v_run.legal_entity_uuid;
    select count(*) into v_n from wfo.wfo_payslip p where p.run_id = p_run_id and p.legal_entity_uuid is not null and p.legal_entity_uuid <> v_run.legal_entity_uuid;
    if v_n > 0 then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'ENTITY_MISMATCH', 'message', v_n || ' payslip(s) belong to a different legal entity than the run.'));
    end if;
    v_ccy := nullif(btrim(v_le.functional_currency_code), '');
    if v_ccy is null then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'ENTITY_NO_CURRENCY', 'message', 'The legal entity has no functional currency. Set it, then post.'));
    elsif btrim(v_run.currency_code) is distinct from v_ccy then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'CURRENCY_MISMATCH', 'message',
        'The run is in ' || coalesce(btrim(v_run.currency_code), 'no currency') || ' but the legal entity''s currency is ' || v_ccy || '. Cancel the run and generate it again.'));
    end if;
    select count(*) into v_nbooks from mfin.accounting_book b where b.legal_entity_id = v_run.legal_entity_uuid and b.book_type = 'PRIMARY' and b.status = 'ACTIVE';
    if v_nbooks = 0 then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'NO_PRIMARY_BOOK', 'message', 'This legal entity has no active PRIMARY book, so payroll cannot be posted for it. Set one up in Accounting first.'));
    elsif v_nbooks > 1 then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'MANY_PRIMARY_BOOKS', 'message', 'This legal entity has more than one active PRIMARY book. Leave exactly one.'));
    else
      select * into v_book from mfin.accounting_book b where b.legal_entity_id = v_run.legal_entity_uuid and b.book_type = 'PRIMARY' and b.status = 'ACTIVE';
      if v_ccy is not null and btrim(v_book.functional_currency_code) is distinct from v_ccy then
        v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'BOOK_CURRENCY', 'message', 'The PRIMARY book''s currency (' || btrim(v_book.functional_currency_code) || ') is not the legal entity''s (' || v_ccy || ').'));
      end if;
    end if;
  end if;

  v_date := coalesce(p_posting_date, v_run.period_end);
  if p_posting_date is not null and p_posting_date is distinct from v_run.period_end then
    if nullif(btrim(p_reason), '') is null then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'DATE_REASON_REQUIRED', 'message', 'A posting date other than the last day of the payroll period needs a reason.'));
    end if;
    if p_posting_date < v_run.period_start then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'DATE_BEFORE_PERIOD', 'message', 'The posting date cannot be before the payroll period starts (' || v_run.period_start || ').'));
    end if;
  end if;
  return jsonb_build_object('errors', v_errors, 'organization_id', v_run.organization_id, 'entity_id', v_run.legal_entity_uuid, 'entity_code', v_le.legal_entity_code,
                            'book_id', v_book.id, 'currency', coalesce(v_ccy, btrim(v_run.currency_code)), 'posting_date', v_date,
                            'payroll_month', v_run.payroll_month, 'period_start', v_run.period_start, 'period_end', v_run.period_end, 'run_status', v_run.status);
end
$f$;
revoke all on function mfin.fn_mfin_payroll_post_check(uuid, date, text) from public, anon, authenticated;

-- ───────────────────────────── preview (READ) ─────────────────────────────
create function mfin.fn_mfin_payroll_post_preview(p_run_id uuid, p_posting_date date default null, p_detail boolean default false) returns jsonb
language plpgsql stable security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare
  v_org bigint; v_run wfo.wfo_payroll_run; v_ctx jsonb; v_built jsonb; v_errors jsonb; v_post mfin.payroll_run_posting; v_ex text; v_status text; v_period uuid; v_period_name text;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_PAYROLL_POSTING');
  select * into v_run from wfo.wfo_payroll_run where run_id = p_run_id;
  if not found then raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002'; end if;
  if v_run.organization_id is distinct from v_org then raise exception 'That run is not in your active organization.' using errcode = '42501'; end if;
  select * into v_post from mfin.payroll_run_posting p where p.run_id = p_run_id and p.status = 'POSTED';
  if found then
    return jsonb_build_object('status', 'POSTED', 'run_id', p_run_id, 'posting_id', v_post.id, 'journal_entry_id', v_post.journal_entry_id, 'posting_date', v_post.posting_date,
                              'currency', v_post.currency_code, 'total_debit', v_post.total_debit, 'total_credit', v_post.total_credit, 'line_count', v_post.line_count, 'errors', '[]'::jsonb);
  end if;
  select e.reason into v_ex from mfin.payroll_run_posting_exclusion e where e.run_id = p_run_id;
  if v_ex is not null then
    return jsonb_build_object('status', 'EXCLUDED', 'run_id', p_run_id, 'reason', v_ex, 'errors', '[]'::jsonb);
  end if;
  v_ctx := mfin.fn_mfin_payroll_post_check(p_run_id, p_posting_date, null);
  v_errors := v_ctx -> 'errors';
  -- A date other than the default needs a reason to POST; the preview shows the rest without insisting on it.
  select coalesce(jsonb_agg(x), '[]'::jsonb) into v_errors from jsonb_array_elements(v_errors) x where x ->> 'code' <> 'DATE_REASON_REQUIRED';
  if v_ctx ->> 'book_id' is not null then
    begin
      v_period := mfin.fn_mfin_period_for_date((v_ctx ->> 'book_id')::uuid, (v_ctx ->> 'posting_date')::date);
      select ap.period_name into v_period_name from mfin.accounting_period ap where ap.id = v_period;
    exception when others then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'PERIOD', 'message', sqlerrm));
    end;
  end if;
  v_built := mfin.fn_mfin_payroll_build_lines(p_run_id);
  v_errors := v_errors || (v_built -> 'errors');
  v_status := case when jsonb_array_length(v_errors) = 0 then 'READY' else 'BLOCKED' end;
  return jsonb_build_object('status', v_status, 'run_id', p_run_id,
    'run', jsonb_build_object('payroll_month', v_run.payroll_month, 'status', v_run.status, 'period_start', v_run.period_start, 'period_end', v_run.period_end),
    'entity', jsonb_build_object('id', v_ctx -> 'entity_id', 'code', v_ctx -> 'entity_code'), 'book_id', v_ctx -> 'book_id',
    'period', jsonb_build_object('id', v_period, 'name', v_period_name), 'posting_date', v_ctx -> 'posting_date', 'currency', v_ctx -> 'currency', 'errors', v_errors,
    'journal', jsonb_build_object('lines', v_built -> 'lines', 'total_debit', v_built -> 'total_debit', 'total_credit', v_built -> 'total_credit'))
    || case when p_detail then jsonb_build_object('detail', v_built -> 'detail') else '{}'::jsonb end;
end
$f$;

-- ───────────────────────────── post (APPROVE) ─────────────────────────────
create function mfin.fn_mfin_payroll_post_run(p_run_id uuid, p_posting_date date default null, p_reason text default null) returns jsonb
language plpgsql security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_run wfo.wfo_payroll_run; v_ex text; v_post mfin.payroll_run_posting; v_ctx jsonb; v_built jsonb;
  v_period uuid; v_batch uuid; v_je uuid; v_number text; v_post_id uuid; v_map jsonb; v_msg text; v_date date; v_book uuid; v_hash text; v_jn text;
begin
  v_org := mfin.fn_mfin_write_org('MFIN_PAYROLL_POSTING', 'APPROVE');
  select * into v_run from wfo.wfo_payroll_run where run_id = p_run_id for update;
  if not found then raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002'; end if;
  if v_run.organization_id is distinct from v_org then raise exception 'That run is not in your active organization.' using errcode = '42501'; end if;
  if v_run.status not in ('processing', 'processed', 'paid') then
    raise exception 'Approve the run before posting it.' using errcode = '23514';
  end if;
  select e.reason into v_ex from mfin.payroll_run_posting_exclusion e where e.run_id = p_run_id;
  if v_ex is not null then raise exception 'This run is excluded from the ledger: %.', v_ex using errcode = '23514'; end if;
  perform pg_advisory_xact_lock(hashtextextended('payroll_post:' || p_run_id::text, 0));
  select * into v_post from mfin.payroll_run_posting p where p.run_id = p_run_id and p.status = 'POSTED';
  if found then
    select j.journal_number into v_jn from mfin.journal_entry j where j.id = v_post.journal_entry_id;
    return jsonb_build_object('posting_id', v_post.id, 'journal_entry_id', v_post.journal_entry_id, 'journal_number', v_jn, 'posting_date', v_post.posting_date,
                              'total_debit', v_post.total_debit, 'line_count', v_post.line_count, 'already_posted', true);
  end if;

  v_ctx := mfin.fn_mfin_payroll_post_check(p_run_id, p_posting_date, p_reason);
  if jsonb_array_length(v_ctx -> 'errors') > 0 then
    select string_agg(x ->> 'message', ' ' order by ord) into v_msg from jsonb_array_elements(v_ctx -> 'errors') with ordinality as t(x, ord);
    raise exception '%', v_msg using errcode = '23514';
  end if;
  v_date := (v_ctx ->> 'posting_date')::date; v_book := (v_ctx ->> 'book_id')::uuid;
  v_period := mfin.fn_mfin_period_for_date(v_book, v_date);   -- raises unless the period is OPEN; its message is passed through
  v_built := mfin.fn_mfin_payroll_build_lines(p_run_id);
  if jsonb_array_length(v_built -> 'errors') > 0 then
    select string_agg(x ->> 'message', ' ' order by ord) into v_msg from jsonb_array_elements(v_built -> 'errors') with ordinality as t(x, ord);
    raise exception '%', v_msg using errcode = '23514';
  end if;
  if jsonb_array_length(v_built -> 'lines') = 0 then
    raise exception 'This run has nothing to post (every amount is zero).' using errcode = '23514';
  end if;
  if (v_built ->> 'total_debit')::numeric <> (v_built ->> 'total_credit')::numeric then
    raise exception 'Internal: the journal does not balance. Nothing was posted.' using errcode = '23514';
  end if;

  v_number := 'JE-PAY-' || to_char(v_run.period_start, 'YYYYMM') || '-' || left(replace(gen_random_uuid()::text, '-', ''), 8);
  v_batch := mfin.fn_mfin_batch_for(v_org, v_book, v_date, 'PAYROLL', v_actor);
  insert into mfin.journal_entry (organization_id, accounting_book_id, accounting_period_id, posting_batch_id, journal_number, journal_date,
                                  source_module_code, source_document_type, source_document_id, description, transaction_currency_code, functional_currency_code,
                                  exchange_rate, status_code, posted_at, status, created_by, updated_by)
  values (v_org, v_book, v_period, v_batch, v_number, v_date, 'PAYROLL', 'PAYROLL_RUN', p_run_id,
          'Payroll ' || to_char(v_run.payroll_month, 'Mon YYYY') || ' — ' || (v_ctx ->> 'entity_code'),
          v_ctx ->> 'currency', v_ctx ->> 'currency', 1, 'POSTED', now(), 'ACTIVE', v_actor, v_actor)
  returning id into v_je;

  with ins as (
    insert into mfin.journal_entry_line (journal_entry_id, line_number, account_id, description, debit_amount, credit_amount, status, created_by, updated_by)
    select v_je, t.ord::integer, (t.x ->> 'account_id')::uuid, t.x ->> 'description', (t.x ->> 'debit')::numeric, (t.x ->> 'credit')::numeric, 'ACTIVE', v_actor, v_actor
    from jsonb_array_elements(v_built -> 'lines') with ordinality as t(x, ord)
    returning id, line_number)
  select jsonb_object_agg(line_number::text, id) into v_map from ins;

  select md5(string_agg(concat_ws('|', d.role_code, coalesce(d.statutory_code, ''), coalesce(d.deduction_type, ''), d.payslip_id, d.source_kind, coalesce(d.source_line_id::text, ''), d.debit, d.credit),
                        ';' order by d.role_code, d.statutory_code, d.deduction_type, d.payslip_id, d.source_kind, d.source_line_id)) into v_hash
  from jsonb_to_recordset(v_built -> 'detail') as d(role_code text, statutory_code text, deduction_type text, payslip_id uuid, source_kind text, source_line_id uuid, debit numeric, credit numeric);

  insert into mfin.payroll_run_posting (organization_id, legal_entity_id, run_id, kind, journal_entry_id, status, posting_date, date_reason, currency_code,
                                        total_debit, total_credit, line_count, source_hash, posted_by)
  values (v_org, v_run.legal_entity_uuid, p_run_id, 'ACCRUAL', v_je, 'POSTED', v_date, case when p_posting_date is not null and p_posting_date <> v_run.period_end then btrim(p_reason) end,
          v_ctx ->> 'currency', (v_built ->> 'total_debit')::numeric, (v_built ->> 'total_credit')::numeric, (v_built ->> 'line_count')::integer, coalesce(v_hash, md5('')), v_actor)
  returning id into v_post_id;

  insert into mfin.payroll_posting_line (posting_id, journal_entry_line_id, line_role, statutory_code, deduction_type, account_id, payslip_id, employee_id, source_kind, source_line_id, debit_amount, credit_amount)
  select v_post_id, (v_map ->> l.ord::text)::uuid, d.role_code, d.statutory_code, d.deduction_type, d.account_id, d.payslip_id, d.employee_id, d.source_kind, d.source_line_id, d.debit, d.credit
  from jsonb_to_recordset(v_built -> 'detail') as d(role_code text, statutory_code text, deduction_type text, account_id uuid, payslip_id uuid, employee_id uuid, source_kind text, source_line_id uuid, debit numeric, credit numeric)
  left join (select t.x ->> 'role_code' as role_code, t.x ->> 'statutory_code' as statutory_code, t.x ->> 'deduction_type' as deduction_type, (t.x ->> 'account_id')::uuid as account_id, t.ord
             from jsonb_array_elements(v_built -> 'lines') with ordinality as t(x, ord)) l
         on l.role_code = d.role_code and l.statutory_code is not distinct from d.statutory_code and l.deduction_type is not distinct from d.deduction_type and l.account_id = d.account_id;

  return jsonb_build_object('posting_id', v_post_id, 'journal_entry_id', v_je, 'journal_number', v_number, 'posting_date', v_date,
                            'total_debit', (v_built ->> 'total_debit')::numeric, 'line_count', (v_built ->> 'line_count')::integer, 'already_posted', false);
end
$f$;

-- ───────────────────────────── reverse (DELETE) ─────────────────────────────
create function mfin.fn_mfin_payroll_reverse_posting(p_run_id uuid, p_reversal_date date, p_reason text) returns jsonb
language plpgsql security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare v_org bigint; v_actor uuid := auth.uid(); v_run wfo.wfo_payroll_run; v_post mfin.payroll_run_posting; v_rev uuid; v_revnum text;
begin
  v_org := mfin.fn_mfin_write_org('MFIN_PAYROLL_POSTING', 'DELETE');
  if nullif(btrim(p_reason), '') is null then raise exception 'A reason is required to reverse a payroll posting.' using errcode = '23514'; end if;
  if p_reversal_date is null then raise exception 'A reversal date is required.' using errcode = '23514'; end if;
  select * into v_run from wfo.wfo_payroll_run where run_id = p_run_id for update;
  if not found then raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002'; end if;
  if v_run.organization_id is distinct from v_org then raise exception 'That run is not in your active organization.' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('payroll_post:' || p_run_id::text, 0));
  select * into v_post from mfin.payroll_run_posting p where p.run_id = p_run_id and p.status = 'POSTED';
  if not found then raise exception 'This run has no active ledger posting to reverse.' using errcode = 'P0002'; end if;
  if v_run.status <> 'processing' then
    raise exception 'A posting can be reversed only while the run is approved and not yet published. After that, correct it with an adjustment run.' using errcode = '23514';
  end if;
  v_rev := mfin.fn_mfin_reverse_journal(v_post.journal_entry_id, p_reversal_date, v_actor, btrim(p_reason));
  update mfin.payroll_run_posting set status = 'REVERSED', reversed_by = v_actor, reversed_at = now(), reversal_reason = btrim(p_reason) where id = v_post.id;
  select j.journal_number into v_revnum from mfin.journal_entry j where j.id = v_rev;
  return jsonb_build_object('posting_id', v_post.id, 'reversal_journal_entry_id', v_rev, 'reversal_journal_number', v_revnum, 'reversal_date', p_reversal_date);
end
$f$;

-- ───────────────────────────── exclude a run from the ledger (APPROVE) ─────────────────────────────
create function mfin.fn_mfin_payroll_exclude_run(p_run_id uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare v_org bigint; v_run wfo.wfo_payroll_run;
begin
  v_org := mfin.fn_mfin_write_org('MFIN_PAYROLL_POSTING', 'APPROVE');
  if nullif(btrim(p_reason), '') is null then raise exception 'A reason is required to exclude a run from the ledger.' using errcode = '23514'; end if;
  select * into v_run from wfo.wfo_payroll_run where run_id = p_run_id for update;
  if not found then raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002'; end if;
  if v_run.organization_id is distinct from v_org then raise exception 'That run is not in your active organization.' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('payroll_post:' || p_run_id::text, 0));
  if exists (select 1 from mfin.payroll_run_posting p where p.run_id = p_run_id and p.status = 'POSTED') then
    raise exception 'This run is already posted to the ledger. Reverse the posting instead.' using errcode = '23514';
  end if;
  if exists (select 1 from mfin.payroll_run_posting_exclusion e where e.run_id = p_run_id) then
    raise exception 'This run is already excluded from the ledger.' using errcode = '23505';
  end if;
  insert into mfin.payroll_run_posting_exclusion (run_id, organization_id, reason, excluded_by) values (p_run_id, v_org, btrim(p_reason), auth.uid());
  return jsonb_build_object('run_id', p_run_id, 'excluded', true, 'reason', btrim(p_reason));
end
$f$;

-- ───────────────────────────── integration errors (READ) ─────────────────────────────
create function mfin.fn_mfin_payroll_integration_errors(p_organization_id bigint, p_payroll_month date default null) returns jsonb
language plpgsql stable security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare v_org bigint; r record; v_ctx jsonb; v_errors jsonb; v_out jsonb := '[]'::jsonb; v_built jsonb;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_PAYROLL_POSTING');
  if p_organization_id is distinct from v_org then raise exception 'That record is not in your active organization.' using errcode = '42501'; end if;
  for r in select pr.run_id, pr.payroll_month, pr.status from wfo.wfo_payroll_run pr
           where pr.organization_id = v_org and pr.status in ('processing', 'processed', 'paid')
             and (p_payroll_month is null or pr.payroll_month = p_payroll_month)
             and not exists (select 1 from mfin.payroll_run_posting_exclusion e where e.run_id = pr.run_id)
             and not exists (select 1 from mfin.payroll_run_posting p where p.run_id = pr.run_id and p.status = 'POSTED')
           order by pr.payroll_month, pr.created_at loop
    v_ctx := mfin.fn_mfin_payroll_post_check(r.run_id, null, null);
    v_errors := v_ctx -> 'errors';
    if v_ctx ->> 'book_id' is not null then
      begin perform mfin.fn_mfin_period_for_date((v_ctx ->> 'book_id')::uuid, (v_ctx ->> 'posting_date')::date);
      exception when others then v_errors := v_errors || jsonb_build_array(jsonb_build_object('code', 'PERIOD', 'message', sqlerrm)); end;
    end if;
    v_built := mfin.fn_mfin_payroll_build_lines(r.run_id);
    v_errors := v_errors || (v_built -> 'errors');
    v_out := v_out || jsonb_build_array(jsonb_build_object('run_id', r.run_id, 'payroll_month', r.payroll_month, 'status', r.status, 'legal_entity_id', v_ctx -> 'entity_id',
                                                          'entity_code', v_ctx -> 'entity_code', 'ready', jsonb_array_length(v_errors) = 0, 'errors', v_errors));
  end loop;
  return v_out;
end
$f$;

-- ───────────────────────────── grants ─────────────────────────────
revoke all on function mfin.fn_mfin_payroll_post_preview(uuid, date, boolean) from public, anon;
revoke all on function mfin.fn_mfin_payroll_post_run(uuid, date, text) from public, anon;
revoke all on function mfin.fn_mfin_payroll_reverse_posting(uuid, date, text) from public, anon;
revoke all on function mfin.fn_mfin_payroll_exclude_run(uuid, text) from public, anon;
revoke all on function mfin.fn_mfin_payroll_integration_errors(bigint, date) from public, anon;
grant execute on function mfin.fn_mfin_payroll_post_preview(uuid, date, boolean) to authenticated;
grant execute on function mfin.fn_mfin_payroll_post_run(uuid, date, text) to authenticated;
grant execute on function mfin.fn_mfin_payroll_reverse_posting(uuid, date, text) to authenticated;
grant execute on function mfin.fn_mfin_payroll_exclude_run(uuid, text) to authenticated;
grant execute on function mfin.fn_mfin_payroll_integration_errors(bigint, date) to authenticated;

-- ───────────────────────────── the edit lock: replaces wfo.check_payslip_lock() (live body edited only) ─────────────────────────────
CREATE OR REPLACE FUNCTION wfo.check_payslip_lock()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
DECLARE
  v_status TEXT;
  v_run    UUID;
BEGIN
  IF TG_OP = 'DELETE' THEN
    SELECT status, run_id INTO v_status, v_run
      FROM wfo.wfo_payslip WHERE payslip_id = OLD.payslip_id;
    IF v_status = 'published' THEN
      RAISE EXCEPTION
        'Cannot delete lines of a published payslip (payslip_id: %)', OLD.payslip_id;
    END IF;
    IF v_run IS NOT NULL AND mfin.fn_mfin_payroll_run_is_posted(v_run) THEN
      RAISE EXCEPTION
        'Payslip lines are locked because the run is posted to the ledger. Reverse the posting first.';
    END IF;
    RETURN OLD;
  END IF;

  SELECT status, run_id INTO v_status, v_run
    FROM wfo.wfo_payslip WHERE payslip_id = NEW.payslip_id;
  IF v_status = 'published' THEN
    RAISE EXCEPTION
      'Cannot modify lines of a published payslip (payslip_id: %)', NEW.payslip_id;
  END IF;
  IF v_run IS NOT NULL AND mfin.fn_mfin_payroll_run_is_posted(v_run) THEN
    RAISE EXCEPTION
      'Payslip lines are locked because the run is posted to the ledger. Reverse the posting first.';
  END IF;
  RETURN NEW;
END;
$function$;


do $postcheck$
begin
  if (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname in ('fn_mfin_payroll_build_lines','fn_mfin_payroll_post_check','fn_mfin_payroll_post_preview','fn_mfin_payroll_post_run','fn_mfin_payroll_reverse_posting','fn_mfin_payroll_exclude_run','fn_mfin_payroll_integration_errors','fn_mfin_payroll_run_is_posted','fn_mfin_guard_payroll_posting_line','fn_mfin_guard_payroll_run_posting')) <> 10 then
    raise exception 'PAY76_POSTCHECK: a new function is missing. Rolling back.';
  end if;
  if (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname in ('fn_mfin_payroll_build_lines','fn_mfin_payroll_post_check','fn_mfin_payroll_post_preview','fn_mfin_payroll_post_run','fn_mfin_payroll_reverse_posting','fn_mfin_payroll_exclude_run','fn_mfin_payroll_integration_errors','fn_mfin_payroll_run_is_posted','fn_mfin_guard_payroll_posting_line','fn_mfin_guard_payroll_run_posting') and prosecdef and proconfig @> array['search_path=mfin, admin, wfo, pg_temp' ]) <> 9 then
    raise exception 'PAY76_POSTCHECK: a new function lost SECURITY DEFINER or its search_path. Rolling back.';
  end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_payroll_build_lines(uuid)', 'execute') or has_function_privilege('authenticated', 'mfin.fn_mfin_payroll_post_check(uuid,date,text)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_payroll_post_run(uuid,date,text)', 'execute') or has_function_privilege('anon', 'mfin.fn_mfin_payroll_run_is_posted(uuid)', 'execute')
     or has_table_privilege('authenticated', 'mfin.payroll_run_posting', 'select') or has_table_privilege('authenticated', 'mfin.payroll_posting_line', 'select')
     or has_table_privilege('authenticated', 'mfin.payroll_run_posting_exclusion', 'select') or has_table_privilege('anon', 'mfin.payroll_run_posting', 'select') then
    raise exception 'PAY76_POSTCHECK: a privilege is wider than intended. Rolling back.';
  end if;
  if (select prosecdef from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'check_payslip_lock') or exists (select 1 from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'check_payslip_lock' and proconfig is not null) then
    raise exception 'PAY76_POSTCHECK: check_payslip_lock must stay SECURITY INVOKER with no SET. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261119076000', 'payroll_ledger_posting');
commit;
