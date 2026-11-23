-- Druthion One / MFin Build Playbook C14b-4 — the migration wizard: runs, typed source totals, the source trial balance,
-- and the live Compare.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14b4_01_migration_wizard_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14b4_01_migration_wizard_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14b4_01_migration_wizard_TEST.sql
--
-- ⚠️ SQL EDITOR: this file creates two tables and enables RLS on them itself; either "Run" choice is fine.
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. No business record, no journal.
-- ⚠️ Applies after C14b-3 (it replaces C14b-3's fn_mfin_import_center_job_params, md5-pinned) and C14b-2 (the crosswalk).
--
-- ============================================================================
-- WHAT (P9 §3; C14b item 5, owner decisions 2, 4, 6, 7)
-- ============================================================================
--   mfin.migration_run              one per accounting book; at most one IN_PROGRESS per organization (decision 7).
--                                   The cut-over date, and the typed source control totals (decision 4): trial-balance
--                                   debits and credits, AR total, AP total.
--   mfin.migration_source_tb_line   the source trial balance's per-account balances, keyed by the OLD code (decision 4),
--                                   versioned (each set is a new version; nothing is deleted).
--   fn_mfin_migration_start(p)        IMPORT on MFIN_ADM_IMPORT   MIGRATION_STARTED
--   fn_mfin_migration_update(p)       IMPORT on MFIN_ADM_IMPORT   cut-over date, typed totals; MIGRATION_UPDATED
--   fn_mfin_migration_set_source_tb(p) IMPORT on MFIN_ADM_IMPORT  the source trial balance; MIGRATION_SOURCE_TB_SET
--   fn_mfin_migration_get(q)          READ on MFIN_ADM_IMPORT     the run, its progress and its imports
--   fn_mfin_migration_compare(q)      READ on MFIN_ADM_IMPORT     the live Compare (decision 2), nothing stored
--   Staged imports join a run by migrationRunId (fn_mfin_import_center_job_params, replaced here).
--
-- THE COMPARE (decision 2: "agree" means exactly 0.00; live, per account and in total):
--   (a) MFin's trial balance at the cut-over date (posted lines dated on or before it, fn_mfin_gl_lines) against the
--       source trial balance placed through the crosswalk (C14b-2): per MFin account, MFin − source = 0.00. Source lines
--       whose old code is UNMAPPED or has no crosswalk entry fail the check if their balance is not zero; IGNORED lines are
--       listed and left out.
--   (b) open AR items = 1100 balance at cut-over = typed source AR total. Open AR items = the non-void opening invoices
--       created by this run's committed open-ar imports (their original amounts).
--   (c) the same for AP: the run's opening bills = 2000 balance (credit) = typed source AP total.
--   (d) 3900 Opening Balance Equity nets to zero at cut-over.
--   (e) debits = credits: MFin's trial balance at cut-over; the typed source totals; the source file's own totals equal
--       the typed ones.
--   allZero = every check passes. C14b-5 completes a run on it.
--
-- ============================================================================
-- DECISIONS (flagged)
-- ============================================================================
--   D1  ⚠️ SUBSTITUTION 5 IS NOT IN THIS FILE (owner decision 6 cannot be met safely). Posting dates the journal at the
--       document's own invoice_date (fn_mfin_post_document), and the live header guard (fn_mfin_document_header_guard,
--       20260930239000) refuses due_date < invoice_date even in import context. Booking an opening invoice on the
--       cut-over date therefore forces its invoice date to the cut-over date and clamps every earlier due date up to it:
--       overdue invoices would lose their age, which decision 6 forbids. Open items in a run keep today's dating
--       (invoice date when a period covers it, else the first period's start). Two ways to get decision 6, each its own
--       file and owner decision: a posting-date column on invoices and bills used by fn_mfin_post_document, or relaxing
--       the header guard to allow due_date < invoice_date in import context only.
--   D2  The control accounts are 1100 (receivable) and 2000 (payable), the codes the live import itself uses.
--   D3  One run per book, ever (decision 7): a second start for the same book is refused; there is no cancel. At most
--       one IN_PROGRESS run per organization. Start takes an optional requestId (L16).
--   D4  The cut-over date is not in the future, and cannot change once the run holds a committed opening-tb, open-ar
--       or open-ap import (those were checked against it).
--   D5  An opening-tb staged in a run must be for the run's book and dated on the run's cut-over date (asOfDate may be
--       omitted; it defaults to it). Other types just link to the run. A run must be IN_PROGRESS to take imports.
--   D6  Amounts are numbers ≥ 0 with at most 2 decimals; a source line is a debit or a credit, not both. ≤ 10,000 lines.
--   D7  Updates take expectedVersion (stale → 40001); identical values change nothing and write no audit row.
--   D8  Completion, sign-off, locks and reopening are C14b-5. This file's runs are only IN_PROGRESS.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_missing text;
begin
  if to_regclass('mfin.migration_run') is not null or to_regclass('mfin.migration_source_tb_line') is not null then
    raise exception 'C14b-4 preflight: already applied. Nothing was changed.';
  end if;
  if to_regclass('mfin.account_crosswalk') is null then raise exception 'C14b-4 preflight: C14b-2 is not applied. Nothing was changed.'; end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_import_center_job_params(text,jsonb,bigint)')) is distinct from '240ce503bc13c1f6c699f03143255d14' then
    raise exception 'C14b-4 preflight: fn_mfin_import_center_job_params is not C14b-3''s body (C14b-3 applied?). Nothing was changed.';
  end if;
  select string_agg(x.s || '.' || x.f, ', ') into v_missing
  from (values ('mfin', 'fn_mfin_gl_lines'), ('mfin', 'fn_mfin_resolve_book'), ('mfin', 'fn_mfin_write_org'), ('mfin', 'fn_mfin_read_org'),
               ('mfin', 'fn_mfin_privileged_orgs'), ('mfin', 'fn_mfin_assert_payload_keys'), ('mfin', 'fn_mfin_log_audit_event')) as x(s, f)
  where not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = x.s and p.proname = x.f);
  if v_missing is not null then raise exception 'C14b-4 preflight: function(s) not found: %. Nothing was changed.', v_missing; end if;
  select string_agg(e.t || '.' || e.c, ', ') into v_missing
  from (values ('ar_invoice', 'total_txn_amount'), ('ar_invoice', 'exchange_rate'), ('ar_invoice', 'status_code'),
               ('ap_invoice', 'total_txn_amount'), ('ap_invoice', 'exchange_rate'), ('ap_invoice', 'status_code'),
               ('import_stage_job', 'migration_run_id'), ('import_stage_row', 'record_id')) as e(t, c)
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = e.t and ic.column_name = e.c);
  if v_missing is not null then raise exception 'C14b-4 preflight (schema drift): column(s) not found: mfin.%. Nothing was changed.', v_missing; end if;
end $$;

-- ============================================================================
-- PART 2 — Tables.
-- ============================================================================
create table mfin.migration_run (
  id                 uuid primary key default gen_random_uuid(),
  organization_id    bigint not null references admin.organization (organization_id),
  accounting_book_id uuid not null references mfin.accounting_book (id),
  cutover_date       date not null,
  status             text not null default 'IN_PROGRESS' check (status in ('IN_PROGRESS')),
  source_tb_debits   numeric(18,2) check (source_tb_debits >= 0),
  source_tb_credits  numeric(18,2) check (source_tb_credits >= 0),
  source_ar_total    numeric(18,2) check (source_ar_total >= 0),
  source_ap_total    numeric(18,2) check (source_ap_total >= 0),
  source_tb_version  integer not null default 0,
  version            integer not null default 1,
  request_id         uuid,
  created_at         timestamptz not null default now(),
  created_by         uuid not null,
  updated_at         timestamptz not null default now(),
  updated_by         uuid not null
);
create unique index uq_mfin_migration_run_book on mfin.migration_run (accounting_book_id);
create unique index uq_mfin_migration_run_one_active on mfin.migration_run (organization_id) where status = 'IN_PROGRESS';
create unique index uq_mfin_migration_run_request on mfin.migration_run (organization_id, created_by, request_id) where request_id is not null;
comment on table mfin.migration_run is 'C14b-4: one migration run per accounting book (cut-over date, typed source totals). Written only by the fn_mfin_migration_* functions. Never deleted.';

create table mfin.migration_source_tb_line (
  id              uuid primary key default gen_random_uuid(),
  run_id          uuid not null references mfin.migration_run (id),
  organization_id bigint not null references admin.organization (organization_id),
  tb_version      integer not null,
  line_number     integer not null,
  source_code     text not null check (btrim(source_code) = source_code and source_code <> '' and length(source_code) <= 60),
  source_name     text check (source_name is null or length(source_name) <= 200),
  debit           numeric(18,2) not null default 0 check (debit >= 0),
  credit          numeric(18,2) not null default 0 check (credit >= 0),
  constraint chk_mfin_migration_source_tb_line_side check (debit = 0 or credit = 0)
);
create unique index uq_mfin_migration_source_tb_line_code on mfin.migration_source_tb_line (run_id, tb_version, upper(source_code));
create index idx_mfin_migration_source_tb_line_run on mfin.migration_source_tb_line (run_id, tb_version);
comment on table mfin.migration_source_tb_line is 'C14b-4: a run''s source trial balance by OLD account code, versioned (the run''s source_tb_version is current). Never deleted.';

alter table mfin.import_stage_job add constraint fk_mfin_import_stage_job_migration_run foreign key (migration_run_id) references mfin.migration_run (id);
create index idx_mfin_import_stage_job_run on mfin.import_stage_job (migration_run_id) where migration_run_id is not null;

create or replace function mfin.fn_mfin_guard_migration_no_delete()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
begin
  raise exception '% rows are never deleted.', tg_table_name using errcode = '42501';
end;
$function$;
revoke all on function mfin.fn_mfin_guard_migration_no_delete() from public, anon, authenticated;
create trigger trg_mfin_migration_run_no_delete before delete on mfin.migration_run for each row execute function mfin.fn_mfin_guard_migration_no_delete();
create trigger trg_mfin_migration_source_tb_line_no_delete before delete on mfin.migration_source_tb_line for each row execute function mfin.fn_mfin_guard_migration_no_delete();

alter table mfin.migration_run enable row level security;
alter table mfin.migration_source_tb_line enable row level security;
create policy mfin_migration_run_active_organization_only on mfin.migration_run as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_migration_run_must_change_password_guard on mfin.migration_run as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
create policy mfin_migration_run_select on mfin.migration_run as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_IMPORT'], 'READ')));
create policy mfin_migration_source_tb_line_active_organization_only on mfin.migration_source_tb_line as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_migration_source_tb_line_must_change_password_guard on mfin.migration_source_tb_line as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
create policy mfin_migration_source_tb_line_select on mfin.migration_source_tb_line as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_IMPORT'], 'READ')));
revoke all on mfin.migration_run, mfin.migration_source_tb_line from public, anon, authenticated;
grant select on mfin.migration_run, mfin.migration_source_tb_line to authenticated;

-- ============================================================================
-- PART 3 — Internal helpers.
-- ============================================================================
create or replace function mfin.fn_mfin_migration_amount(p_value jsonb, p_what text)
returns numeric
language plpgsql
immutable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare v numeric;
begin
  if p_value is null or p_value = 'null'::jsonb or btrim(p_value #>> '{}') = '' then return null; end if;
  begin v := (p_value #>> '{}')::numeric; exception when others then
    raise exception '% must be a number.', p_what using errcode = '23514';
  end;
  if v < 0 or v <> round(v, 2) then raise exception '% must be zero or more, with at most two decimals.', p_what using errcode = '23514'; end if;
  return v;
end;
$function$;
revoke all on function mfin.fn_mfin_migration_amount(jsonb, text) from public, anon, authenticated;

create or replace function mfin.fn_mfin_migration_run_json(p_run uuid)
returns jsonb
language sql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select to_jsonb(r) - 'request_id' - 'organization_id' - 'accounting_book_id'
         || jsonb_build_object('runId', r.id, 'organizationId', r.organization_id, 'bookCode', to_jsonb(ab) ->> 'book_code',
              'cutoverDate', r.cutover_date, 'status', r.status, 'version', r.version,
              'sourceTotals', jsonb_build_object('tbDebits', r.source_tb_debits, 'tbCredits', r.source_tb_credits,
                                                 'arTotal', r.source_ar_total, 'apTotal', r.source_ap_total),
              'sourceTbVersion', r.source_tb_version,
              'sourceTbLines', (select count(*) from mfin.migration_source_tb_line l where l.run_id = r.id and l.tb_version = r.source_tb_version))
  from mfin.migration_run r join mfin.accounting_book ab on ab.id = r.accounting_book_id where r.id = p_run
$function$;
revoke all on function mfin.fn_mfin_migration_run_json(uuid) from public, anon, authenticated;

-- The Compare (decision 2). Internal: the RPC and C14b-5's completion call it.
create or replace function mfin.fn_mfin_migration_compare_core(p_run uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  r record; v_accounts jsonb; v_unmapped jsonb; v_ignored jsonb; a_pass boolean;
  v_ar_items numeric; v_ar_ctl numeric; v_ap_items numeric; v_ap_ctl numeric; v_3900 numeric;
  v_mdr numeric; v_mcr numeric; v_fdr numeric; v_fcr numeric; b_pass boolean; c_pass boolean; d_pass boolean; e_pass boolean;
begin
  select * into r from mfin.migration_run where id = p_run;
  if r.id is null then raise exception 'Internal: run % not found.', p_run; end if;

  with gl as (
    select g.account_id, g.account_code, g.account_name, round(sum(coalesce(g.debit, 0) - coalesce(g.credit, 0)), 2) as bal
    from mfin.fn_mfin_gl_lines(r.accounting_book_id, null, r.cutover_date) g group by 1, 2, 3),
  src as (
    select l.source_code, l.source_name, l.debit - l.credit as bal, x.status, x.account_id
    from mfin.migration_source_tb_line l
    left join mfin.account_crosswalk x on x.organization_id = r.organization_id and x.accounting_book_id = r.accounting_book_id and upper(x.source_code) = upper(l.source_code)
    where l.run_id = r.id and l.tb_version = r.source_tb_version),
  placed as (select s.account_id, sum(s.bal) as bal from src s where s.status = 'MAPPED' group by 1),
  acct as (
    select coalesce(g.account_id, p.account_id) as account_id, coalesce(g.bal, 0) as mfin, coalesce(p.bal, 0) as source
    from gl g full join placed p on p.account_id = g.account_id)
  select coalesce(jsonb_agg(jsonb_build_object('accountCode', a.account_code, 'accountName', to_jsonb(a) ->> 'account_name',
                    'mfin', x.mfin, 'source', x.source, 'difference', x.mfin - x.source) order by a.account_code)
                  filter (where x.mfin <> 0 or x.source <> 0), '[]'::jsonb),
         (select coalesce(jsonb_agg(jsonb_build_object('sourceCode', s.source_code, 'sourceName', s.source_name, 'balance', s.bal,
                    'crosswalk', coalesce(s.status, 'NO_ENTRY')) order by upper(s.source_code)), '[]'::jsonb)
          from src s where s.status is distinct from 'MAPPED' and s.status is distinct from 'IGNORED'),
         (select coalesce(jsonb_agg(jsonb_build_object('sourceCode', s.source_code, 'balance', s.bal) order by upper(s.source_code)), '[]'::jsonb)
          from src s where s.status = 'IGNORED')
    into v_accounts, v_unmapped, v_ignored
  from acct x join mfin.account a on a.id = x.account_id;
  a_pass := r.source_tb_version > 0
            and not exists (select 1 from jsonb_array_elements(v_accounts) e where (e->>'difference')::numeric <> 0)
            and not exists (select 1 from jsonb_array_elements(v_unmapped) e where (e->>'balance')::numeric <> 0);

  select round(coalesce(sum(i.total_txn_amount * coalesce(i.exchange_rate, 1)), 0), 2) into v_ar_items
  from mfin.ar_invoice i
  where i.status_code is distinct from 'VOID'
    and i.id in (select sr.record_id from mfin.import_stage_row sr join mfin.import_stage_job j on j.id = sr.job_id
                 where j.migration_run_id = r.id and j.import_type = 'open-ar' and j.status = 'COMMITTED');
  select round(coalesce(sum(i.total_txn_amount * coalesce(i.exchange_rate, 1)), 0), 2) into v_ap_items
  from mfin.ap_invoice i
  where i.status_code is distinct from 'VOID'
    and i.id in (select sr.record_id from mfin.import_stage_row sr join mfin.import_stage_job j on j.id = sr.job_id
                 where j.migration_run_id = r.id and j.import_type = 'open-ap' and j.status = 'COMMITTED');
  select round(coalesce(sum(case when g.account_code = '1100' then coalesce(g.debit, 0) - coalesce(g.credit, 0) end), 0), 2),
         round(coalesce(sum(case when g.account_code = '2000' then coalesce(g.credit, 0) - coalesce(g.debit, 0) end), 0), 2),
         round(coalesce(sum(case when g.account_code = '3900' then coalesce(g.debit, 0) - coalesce(g.credit, 0) end), 0), 2)
    into v_ar_ctl, v_ap_ctl, v_3900
  from mfin.fn_mfin_gl_lines(r.accounting_book_id, null, r.cutover_date) g;
  b_pass := r.source_ar_total is not null and v_ar_items = v_ar_ctl and v_ar_ctl = r.source_ar_total;
  c_pass := r.source_ap_total is not null and v_ap_items = v_ap_ctl and v_ap_ctl = r.source_ap_total;
  d_pass := v_3900 = 0;

  select round(coalesce(sum(greatest(x.bal, 0)), 0), 2), round(coalesce(sum(greatest(-x.bal, 0)), 0), 2) into v_mdr, v_mcr
  from (select sum(coalesce(g.debit, 0) - coalesce(g.credit, 0)) as bal from mfin.fn_mfin_gl_lines(r.accounting_book_id, null, r.cutover_date) g group by g.account_id) x;
  select coalesce(sum(l.debit), 0), coalesce(sum(l.credit), 0) into v_fdr, v_fcr
  from mfin.migration_source_tb_line l where l.run_id = r.id and l.tb_version = r.source_tb_version;
  e_pass := v_mdr = v_mcr and r.source_tb_debits is not null and r.source_tb_credits is not null
            and r.source_tb_debits = r.source_tb_credits and v_fdr = r.source_tb_debits and v_fcr = r.source_tb_credits;

  return jsonb_build_object('runId', r.id, 'cutoverDate', r.cutover_date, 'computedAt', now(),
    'allZero', a_pass and b_pass and c_pass and d_pass and e_pass,
    'checks', jsonb_build_object(
      'a', jsonb_build_object('pass', a_pass, 'sourceTbGiven', r.source_tb_version > 0, 'accounts', v_accounts, 'unmapped', v_unmapped, 'ignored', v_ignored,
                              'totalAbsoluteDifference', (select coalesce(sum(abs((e->>'difference')::numeric)), 0) from jsonb_array_elements(v_accounts) e)),
      'b', jsonb_build_object('pass', b_pass, 'openItems', v_ar_items, 'controlBalance1100', v_ar_ctl, 'sourceTyped', r.source_ar_total),
      'c', jsonb_build_object('pass', c_pass, 'openItems', v_ap_items, 'controlBalance2000', v_ap_ctl, 'sourceTyped', r.source_ap_total),
      'd', jsonb_build_object('pass', d_pass, 'balance3900', v_3900),
      'e', jsonb_build_object('pass', e_pass, 'mfinDebits', v_mdr, 'mfinCredits', v_mcr, 'sourceTypedDebits', r.source_tb_debits,
                              'sourceTypedCredits', r.source_tb_credits, 'sourceFileDebits', v_fdr, 'sourceFileCredits', v_fcr)));
end;
$function$;
revoke all on function mfin.fn_mfin_migration_compare_core(uuid) from public, anon, authenticated;

-- The run a caller names, in the caller's organization (raises otherwise).
create or replace function mfin.fn_mfin_migration_run_for(p_run uuid, p_org bigint, p_lock boolean)
returns uuid
language plpgsql
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare v uuid;
begin
  if p_run is null then raise exception 'A run is required.' using errcode = 'null_value_not_allowed'; end if;
  if p_lock then select id into v from mfin.migration_run where id = p_run and organization_id = p_org for update;
  else select id into v from mfin.migration_run where id = p_run and organization_id = p_org; end if;
  if v is null then raise exception 'That migration run does not exist in this organization.' using errcode = 'foreign_key_violation'; end if;
  return v;
end;
$function$;
revoke all on function mfin.fn_mfin_migration_run_for(uuid, bigint, boolean) from public, anon, authenticated;

-- ============================================================================
-- PART 4 — The job-parameters hook, replaced (D5). C14b-3's body is restored by the rollback.
-- ============================================================================
create or replace function mfin.fn_mfin_import_center_job_params(p_type text, p_payload jsonb, p_org bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_origin text; v_date date; v_book uuid; v_run uuid; v_status text; v_cut date; v_run_book uuid;
begin
  v_origin := upper(coalesce(nullif(btrim(coalesce(p_payload->>'origin', '')), ''), 'IMPORT_CENTER'));
  if v_origin not in ('IMPORT_CENTER', 'GETTING_STARTED') then
    raise exception 'origin must be IMPORT_CENTER or GETTING_STARTED.' using errcode = 'invalid_parameter_value';
  end if;
  v_run := nullif(p_payload->>'migrationRunId', '')::uuid;
  if v_run is not null then
    select m.status, m.cutover_date, m.accounting_book_id into v_status, v_cut, v_run_book from mfin.migration_run m where m.id = v_run and m.organization_id = p_org;
    if v_status is null then raise exception 'That migration run does not exist in this organization.' using errcode = 'foreign_key_violation'; end if;
    if v_status <> 'IN_PROGRESS' then
      raise exception 'Migration run % is %; reopen it to import into it.', v_run, v_status using errcode = '23514';
    end if;
  end if;
  if p_type <> 'opening-tb' then
    if nullif(p_payload->>'asOfDate', '') is not null or nullif(p_payload->>'bookCode', '') is not null then
      raise exception 'asOfDate and bookCode apply to opening-tb only; % rows pick their book themselves.', p_type using errcode = 'invalid_parameter_value';
    end if;
    return jsonb_build_object('origin', v_origin, 'migrationRunId', v_run);
  end if;
  v_date := coalesce(nullif(p_payload->>'asOfDate', '')::date, v_cut);
  if v_date is null then
    raise exception 'Give the cut-over date (asOfDate): the day the balances are as of.' using errcode = 'null_value_not_allowed';
  end if;
  if v_date > current_date then raise exception 'The cut-over date cannot be in the future.' using errcode = 'invalid_parameter_value'; end if;
  v_book := mfin.fn_mfin_resolve_book(p_org, coalesce(nullif(p_payload->>'bookCode', ''),
              (select to_jsonb(ab) ->> 'book_code' from mfin.accounting_book ab where ab.id = v_run_book)));
  if v_book is null then raise exception 'This organization has no accounting book. Run MFIN setup first.' using errcode = 'P0002'; end if;
  if v_run is not null and (v_book <> v_run_book or v_date <> v_cut) then
    raise exception 'An opening trial balance in migration run % must be for its book and dated on its cut-over date (%).', v_run, v_cut using errcode = '23514';
  end if;
  return jsonb_build_object('origin', v_origin, 'asOfDate', v_date, 'bookId', v_book, 'migrationRunId', v_run);
end;
$function$;

-- ============================================================================
-- PART 5 — The RPCs.
-- ============================================================================
create or replace function mfin.fn_mfin_migration_start(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_actor uuid := auth.uid(); v_book uuid; v_date date; v_request uuid; v_id uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['bookCode', 'cutoverDate', 'requestId'], 'The migration run');
  -- Authenticated, active app user, active organization, IMPORT on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'IMPORT');
  if admin.fn_session_must_change_password() is true then raise exception 'Password change is required before using this service.' using errcode = '42501'; end if;
  if admin.fn_caller_organization_id() is distinct from v_org then raise exception 'The current session has no organization.' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('mfin.migration_run:' || v_org, 0));
  v_request := nullif(p_payload->>'requestId', '')::uuid;
  if v_request is not null then
    select id into v_id from mfin.migration_run where organization_id = v_org and created_by = v_actor and request_id = v_request;
    if v_id is not null then return jsonb_build_object('outcome', 'STARTED', 'alreadyStarted', true) || mfin.fn_mfin_migration_run_json(v_id); end if;
  end if;
  v_book := mfin.fn_mfin_resolve_book(v_org, p_payload->>'bookCode');
  if v_book is null then raise exception 'This organization has no accounting book. Run MFIN setup first.' using errcode = 'P0002'; end if;
  v_date := nullif(p_payload->>'cutoverDate', '')::date;
  if v_date is null then raise exception 'Give the cut-over date: the day the old system''s balances are as of.' using errcode = 'null_value_not_allowed'; end if;
  if v_date > current_date then raise exception 'The cut-over date cannot be in the future.' using errcode = 'invalid_parameter_value'; end if;
  if exists (select 1 from mfin.migration_run where accounting_book_id = v_book) then
    raise exception 'This book already has a migration run; there is one run per book.' using errcode = '23505';
  end if;
  if exists (select 1 from mfin.migration_run where organization_id = v_org and status = 'IN_PROGRESS') then
    raise exception 'Another migration run is in progress in this organization; complete it first.' using errcode = '23505';
  end if;
  insert into mfin.migration_run (organization_id, accounting_book_id, cutover_date, request_id, created_by, updated_by)
  values (v_org, v_book, v_date, v_request, v_actor, v_actor) returning id into v_id;
  perform mfin.fn_mfin_log_audit_event('MIGRATION_STARTED', 'migration_run', v_id, jsonb_build_object('cutoverDate', v_date, 'bookId', v_book));
  return jsonb_build_object('outcome', 'STARTED', 'alreadyStarted', false) || mfin.fn_mfin_migration_run_json(v_id);
end;
$function$;

create or replace function mfin.fn_mfin_migration_update(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_run uuid; r record; v_date date; v_dr numeric; v_cr numeric; v_ar numeric; v_ap numeric; v_changed jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload,
    array['runId', 'expectedVersion', 'cutoverDate', 'sourceTbDebits', 'sourceTbCredits', 'sourceArTotal', 'sourceApTotal'], 'The migration run update');
  -- Authenticated, active app user, active organization, IMPORT on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'IMPORT');
  if admin.fn_session_must_change_password() is true then raise exception 'Password change is required before using this service.' using errcode = '42501'; end if;
  if admin.fn_caller_organization_id() is distinct from v_org then raise exception 'The current session has no organization.' using errcode = '42501'; end if;
  v_run := mfin.fn_mfin_migration_run_for(nullif(p_payload->>'runId', '')::uuid, v_org, true);
  select * into r from mfin.migration_run where id = v_run;
  if r.status <> 'IN_PROGRESS' then raise exception 'This migration run is %; reopen it to change it.', r.status using errcode = '23514'; end if;
  if nullif(p_payload->>'expectedVersion', '') is null then raise exception 'expectedVersion is required.' using errcode = 'null_value_not_allowed'; end if;
  if (p_payload->>'expectedVersion')::int <> r.version then
    raise exception 'This run was changed by someone else (version % now, % expected). Reload it.', r.version, p_payload->>'expectedVersion' using errcode = '40001';
  end if;
  v_date := case when p_payload ? 'cutoverDate' then nullif(p_payload->>'cutoverDate', '')::date else r.cutover_date end;
  if v_date is null then raise exception 'The cut-over date cannot be cleared.' using errcode = 'null_value_not_allowed'; end if;
  if v_date > current_date then raise exception 'The cut-over date cannot be in the future.' using errcode = 'invalid_parameter_value'; end if;
  if v_date <> r.cutover_date and exists (select 1 from mfin.import_stage_job j where j.migration_run_id = r.id and j.status = 'COMMITTED'
                                          and j.import_type in ('opening-tb', 'open-ar', 'open-ap')) then
    raise exception 'The cut-over date cannot change: this run already holds committed opening imports checked against %.', r.cutover_date using errcode = '23514';
  end if;
  v_dr := case when p_payload ? 'sourceTbDebits' then mfin.fn_mfin_migration_amount(p_payload->'sourceTbDebits', 'sourceTbDebits') else r.source_tb_debits end;
  v_cr := case when p_payload ? 'sourceTbCredits' then mfin.fn_mfin_migration_amount(p_payload->'sourceTbCredits', 'sourceTbCredits') else r.source_tb_credits end;
  v_ar := case when p_payload ? 'sourceArTotal' then mfin.fn_mfin_migration_amount(p_payload->'sourceArTotal', 'sourceArTotal') else r.source_ar_total end;
  v_ap := case when p_payload ? 'sourceApTotal' then mfin.fn_mfin_migration_amount(p_payload->'sourceApTotal', 'sourceApTotal') else r.source_ap_total end;
  v_changed := jsonb_strip_nulls(jsonb_build_object(
    'cutoverDate', case when v_date <> r.cutover_date then v_date end,
    'sourceTbDebits', case when v_dr is distinct from r.source_tb_debits then coalesce(v_dr::text, 'cleared') end,
    'sourceTbCredits', case when v_cr is distinct from r.source_tb_credits then coalesce(v_cr::text, 'cleared') end,
    'sourceArTotal', case when v_ar is distinct from r.source_ar_total then coalesce(v_ar::text, 'cleared') end,
    'sourceApTotal', case when v_ap is distinct from r.source_ap_total then coalesce(v_ap::text, 'cleared') end));
  if v_changed = '{}'::jsonb then
    return jsonb_build_object('outcome', 'UPDATED', 'changed', false) || mfin.fn_mfin_migration_run_json(r.id);
  end if;
  update mfin.migration_run set cutover_date = v_date, source_tb_debits = v_dr, source_tb_credits = v_cr, source_ar_total = v_ar, source_ap_total = v_ap,
         version = version + 1, updated_at = now(), updated_by = v_actor where id = r.id;
  perform mfin.fn_mfin_log_audit_event('MIGRATION_UPDATED', 'migration_run', r.id, v_changed);
  return jsonb_build_object('outcome', 'UPDATED', 'changed', true) || mfin.fn_mfin_migration_run_json(r.id);
end;
$function$;

create or replace function mfin.fn_mfin_migration_set_source_tb(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_run uuid; r record; v_lines jsonb; e record; v_problems text[] := '{}'; v_seen text[] := '{}';
  v_code text; v_dr numeric; v_cr numeric; v_ver int; v_n int := 0;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['runId', 'expectedVersion', 'lines'], 'The source trial balance');
  -- Authenticated, active app user, active organization, IMPORT on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'IMPORT');
  if admin.fn_session_must_change_password() is true then raise exception 'Password change is required before using this service.' using errcode = '42501'; end if;
  if admin.fn_caller_organization_id() is distinct from v_org then raise exception 'The current session has no organization.' using errcode = '42501'; end if;
  v_run := mfin.fn_mfin_migration_run_for(nullif(p_payload->>'runId', '')::uuid, v_org, true);
  select * into r from mfin.migration_run where id = v_run;
  if r.status <> 'IN_PROGRESS' then raise exception 'This migration run is %; reopen it to change it.', r.status using errcode = '23514'; end if;
  if nullif(p_payload->>'expectedVersion', '') is null or (p_payload->>'expectedVersion')::int <> r.version then
    raise exception 'This run was changed by someone else (version % now, % expected). Reload it.', r.version, coalesce(p_payload->>'expectedVersion', 'none') using errcode = '40001';
  end if;
  v_lines := p_payload->'lines';
  if v_lines is null or jsonb_typeof(v_lines) <> 'array' or jsonb_array_length(v_lines) = 0 then raise exception 'lines must be a non-empty list.' using errcode = 'invalid_parameter_value'; end if;
  if jsonb_array_length(v_lines) > 10000 then raise exception 'At most 10,000 source lines.' using errcode = 'invalid_parameter_value'; end if;
  for e in select value as v, ordinality as n from jsonb_array_elements(v_lines) with ordinality loop
    if jsonb_typeof(e.v) <> 'object' then v_problems := v_problems || format('line %s is not an object', e.n); continue; end if;
    begin perform mfin.fn_mfin_assert_payload_keys(e.v, array['sourceCode', 'sourceName', 'debit', 'credit'], 'A source line');
    exception when others then v_problems := v_problems || format('line %s: %s', e.n, sqlerrm); continue; end;
    v_code := nullif(btrim(coalesce(e.v->>'sourceCode', '')), '');
    if v_code is null or length(v_code) > 60 then v_problems := v_problems || format('line %s: sourceCode is required, at most 60 characters', e.n); continue; end if;
    if upper(v_code) = any (v_seen) then v_problems := v_problems || format('line %s (%s): the same old code appears twice', e.n, v_code); continue; end if;
    v_seen := v_seen || upper(v_code);
    begin
      v_dr := coalesce(mfin.fn_mfin_migration_amount(e.v->'debit', 'debit'), 0);
      v_cr := coalesce(mfin.fn_mfin_migration_amount(e.v->'credit', 'credit'), 0);
    exception when others then v_problems := v_problems || format('line %s (%s): %s', e.n, v_code, sqlerrm); continue; end;
    if v_dr <> 0 and v_cr <> 0 then v_problems := v_problems || format('line %s (%s): a balance is a debit or a credit, not both', e.n, v_code); end if;
    if length(e.v->>'sourceName') > 200 then v_problems := v_problems || format('line %s (%s): sourceName is at most 200 characters', e.n, v_code); end if;
  end loop;
  if cardinality(v_problems) > 0 then
    raise exception 'The source trial balance was not saved (% problem(s)): %.', cardinality(v_problems), array_to_string(v_problems[1:20], '; ') using errcode = '23514';
  end if;
  v_ver := r.source_tb_version + 1;
  insert into mfin.migration_source_tb_line (run_id, organization_id, tb_version, line_number, source_code, source_name, debit, credit)
  select r.id, v_org, v_ver, x.n, btrim(x.v->>'sourceCode'), nullif(btrim(coalesce(x.v->>'sourceName', '')), ''),
         coalesce(mfin.fn_mfin_migration_amount(x.v->'debit', 'debit'), 0), coalesce(mfin.fn_mfin_migration_amount(x.v->'credit', 'credit'), 0)
  from jsonb_array_elements(v_lines) with ordinality as x(v, n);
  get diagnostics v_n = row_count;
  update mfin.migration_run set source_tb_version = v_ver, version = version + 1, updated_at = now(), updated_by = v_actor where id = r.id;
  perform mfin.fn_mfin_log_audit_event('MIGRATION_SOURCE_TB_SET', 'migration_run', r.id,
    jsonb_build_object('tbVersion', v_ver, 'lines', v_n,
      'debits', (select sum(debit) from mfin.migration_source_tb_line where run_id = r.id and tb_version = v_ver),
      'credits', (select sum(credit) from mfin.migration_source_tb_line where run_id = r.id and tb_version = v_ver)));
  return jsonb_build_object('outcome', 'SAVED', 'lines', v_n) || mfin.fn_mfin_migration_run_json(r.id);
end;
$function$;

create or replace function mfin.fn_mfin_migration_get(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_run uuid; v_book uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb), array['runId', 'bookCode'], 'The migration run query');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then raise exception 'Password change is required before using this service.' using errcode = '42501'; end if;
  if nullif(p_query->>'runId', '') is not null then
    v_run := mfin.fn_mfin_migration_run_for((p_query->>'runId')::uuid, v_org, false);
  else
    v_book := mfin.fn_mfin_resolve_book(v_org, p_query->>'bookCode');
    select id into v_run from mfin.migration_run where organization_id = v_org and accounting_book_id = v_book;
    if v_run is null then return jsonb_build_object('run', null); end if;
  end if;
  return jsonb_build_object('run', mfin.fn_mfin_migration_run_json(v_run),
    'progress', jsonb_build_object(
      'imports', (select coalesce(jsonb_object_agg(t.import_type, t.n), '{}'::jsonb) from
                    (select j.import_type, jsonb_build_object('committed', count(*) filter (where j.status = 'COMMITTED'),
                              'staged', count(*) filter (where j.status = 'STAGED')) as n
                     from mfin.import_stage_job j where j.migration_run_id = v_run group by 1) t),
      'sourceCodesWithoutMapping', (select count(*) from mfin.migration_source_tb_line l join mfin.migration_run r on r.id = l.run_id and l.tb_version = r.source_tb_version
                                    left join mfin.account_crosswalk x on x.organization_id = r.organization_id and x.accounting_book_id = r.accounting_book_id and upper(x.source_code) = upper(l.source_code)
                                    where r.id = v_run and (x.id is null or x.status = 'UNMAPPED')),
      'sourceTotalsTyped', (select source_tb_debits is not null and source_tb_credits is not null and source_ar_total is not null and source_ap_total is not null
                            from mfin.migration_run where id = v_run)));
end;
$function$;

create or replace function mfin.fn_mfin_migration_compare(p_query jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb), array['runId'], 'The compare request');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then raise exception 'Password change is required before using this service.' using errcode = '42501'; end if;
  return mfin.fn_mfin_migration_compare_core(mfin.fn_mfin_migration_run_for(nullif(p_query->>'runId', '')::uuid, v_org, false));
end;
$function$;

comment on function mfin.fn_mfin_migration_start(jsonb) is 'C14b-4: start the one migration run of a book (IMPORT on MFIN_ADM_IMPORT); MIGRATION_STARTED.';
comment on function mfin.fn_mfin_migration_update(jsonb) is 'C14b-4: change a run''s cut-over date or typed source totals (IMPORT, expectedVersion); MIGRATION_UPDATED.';
comment on function mfin.fn_mfin_migration_set_source_tb(jsonb) is 'C14b-4: a new version of the run''s source trial balance by old code (IMPORT, expectedVersion); MIGRATION_SOURCE_TB_SET.';
comment on function mfin.fn_mfin_migration_get(jsonb) is 'C14b-4: a run and its progress (READ on MFIN_ADM_IMPORT).';
comment on function mfin.fn_mfin_migration_compare(jsonb) is 'C14b-4: the live Compare, checks a-e, exactly 0.00 (READ on MFIN_ADM_IMPORT); nothing stored.';
revoke all on function mfin.fn_mfin_migration_start(jsonb), mfin.fn_mfin_migration_update(jsonb), mfin.fn_mfin_migration_set_source_tb(jsonb),
                       mfin.fn_mfin_migration_get(jsonb), mfin.fn_mfin_migration_compare(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_migration_start(jsonb), mfin.fn_mfin_migration_update(jsonb), mfin.fn_mfin_migration_set_source_tb(jsonb),
                          mfin.fn_mfin_migration_get(jsonb), mfin.fn_mfin_migration_compare(jsonb) to authenticated;

-- ============================================================================
-- PART 6 — Closing assertions.
-- ============================================================================
do $$
declare v_bad text;
begin
  select string_agg(t, ', ') into v_bad from unnest(array['migration_run', 'migration_source_tb_line']) t
  where not (select relrowsecurity from pg_class where oid = ('mfin.' || t)::regclass)
     or (select count(*) from pg_policies where schemaname = 'mfin' and tablename = t) <> 3
     or has_table_privilege('authenticated', 'mfin.' || t, 'insert') or has_table_privilege('authenticated', 'mfin.' || t, 'update')
     or has_table_privilege('anon', 'mfin.' || t, 'select') or not has_table_privilege('authenticated', 'mfin.' || t, 'select');
  if v_bad is not null then raise exception 'RLS / table privileges are wrong on: mfin.%.', v_bad; end if;
  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and (p.proname like 'fn_mfin_migration%' or p.proname in ('fn_mfin_guard_migration_no_delete', 'fn_mfin_import_center_job_params'))
    and (not p.prosecdef or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%') or has_function_privilege('anon', p.oid, 'execute')
         or has_function_privilege('authenticated', p.oid, 'execute')
            <> (p.proname in ('fn_mfin_migration_start', 'fn_mfin_migration_update', 'fn_mfin_migration_set_source_tb', 'fn_mfin_migration_get', 'fn_mfin_migration_compare')));
  if v_bad is not null then raise exception 'Function attributes or execute grants are wrong on: %.', v_bad; end if;
  raise notice 'C14b-4 applied: migration runs, the source trial balance, the live Compare (a-e); substitution 5 deliberately not included (header D1).';
end $$;

notify pgrst, 'reload schema';

commit;
