-- Druthion One / MFin Build Playbook C14b-3 — the opening trial balance as a seventh staged import type (opening-tb).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14b3_01_opening_tb_staged_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14b3_01_opening_tb_staged_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14b3_01_opening_tb_staged_TEST.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It posts no journal when applied.
-- ⚠️ Applies after C14, C14b-1 and C14b-0. It REPLACES six functions; each current body is md5-pinned in PART 1, and the
--    rollback restores each one byte for byte.
--
-- ============================================================================
-- WHY (C14b item 6; owner decisions 5 and 9)
-- ============================================================================
-- Opening balances reach MFin today only through mfin.fn_mfin_post_opening_balances, and the LIVE version of it (the
-- 20261013190000 rewrite, md5 bb015ca7…) validates nothing (C14b-0's header): it takes raw journal lines. The screen's
-- panel cannot call it successfully, and C14b-0 revokes it from clients. This file gives the opening trial balance the
-- C14 staged path, for both screens that post one: the Import Center and Getting Started (MFIN_ADM_SETUP, live since P3).
--   stage    every row checked (go-live's rules, restored), the job checked (one live opening balance per book, an OPEN
--            period on the as-of date); nothing posted.
--   preview / jobs / discard  as for the other six types.
--   commit   re-checks every row and the job against current data, then posts ONE balanced journal (the difference to
--            3900 Opening Balance Equity) through a private copy of the live posting function, all or nothing.
--
-- ============================================================================
-- WHAT CHANGES
-- ============================================================================
--   New      mfin.fn_mfin_import_center_field_spec(type)   the six live types' spec, plus opening-tb (accountCode*, debit, credit)
--            mfin.fn_mfin_import_tb_check(org, book, asOf, rows)  the row and job validator for opening-tb (internal)
--            mfin.fn_mfin_post_opening_balances_staged(jsonb)      the LIVE fn_mfin_post_opening_balances with one substitution:
--                       its privilege line (CREATE on MFIN_ADM_PERIOD) becomes IMPORT on MFIN_ADM_IMPORT. Internal: only
--                       fn_mfin_import_commit calls it, with lines it has just validated.
--            mfin.fn_mfin_import_center_job_params(type, payload, org)  job-level parameters (asOfDate, bookCode, origin,
--                       migrationRunId), so C14b-4 replaces this one small function instead of stage and commit again.
--   Replaced (md5-pinned; rollback restores): fn_mfin_import_stage, fn_mfin_import_commit, fn_mfin_import_center_screen,
--            fn_mfin_import_center_job_json (C14), fn_mfin_import_mapping_problems, fn_mfin_import_template (C14b-1).
--   Tables   import_stage_job: + as_of_date, accounting_book_id, origin, migration_run_id, journal_entry_id; the COMMITTED
--            state accepts a journal instead of a live-import history row; 'opening-tb' allowed in import_stage_job,
--            import_preset and import_mapping.
--   Grants   IMPORT on MFIN_ACC_JOURNAL for OWNER, ACCOUNTANT, MFIN_ADMIN, FINAD where missing (ledger 'C14b3').
--
-- ============================================================================
-- DECISIONS (flagged)
-- ============================================================================
--   D1  Privileges (owner decision 5): stage, commit and discard of opening-tb need IMPORT on MFIN_ADM_IMPORT and IMPORT
--       on the journal screen (MFIN_ACC_JOURNAL). P2_05 gave OWNER and ACCOUNTANT only R C DL there, so this file adds
--       IMPORT there for the same four roles C14 granted IMPORT to (additive, ledgered).
--   D2  Getting Started uses the same functions with origin = 'GETTING_STARTED' (recorded on the job and in the audit
--       detail); the privilege rule is the same, not a second one keyed to MFIN_ADM_SETUP.
--   D3  Row rules (go-live's, which the live rewrite lost): accountCode required, ≤ 30 characters, in the book's own
--       chart; not 3900 (calculated); not a control account (receivables and payables come from open items); ACTIVE and
--       postable; at most once a file; debit and credit are numbers, not negative, not both non-zero. A row with neither
--       amount is valid and posts nothing. Every row's problems are reported, not just the first.
--   D4  Job rules: asOfDate is required and not in the future; the period covering it in the book is OPEN; the book has
--       no live opening balance (a posted OPENING_BALANCE journal not reversed — go-live's rule; reverse it to replace
--       it); at least one row carries an amount. A failing job rule refuses staging (returned and audited, like
--       DUPLICATE_CONTENT) and, at commit, fails the job.
--   D5  The journal is posted only through the copy of the live function, so numbering, the 3900 plug, the period rule
--       and fn_mfin_write_journal behave exactly as live. Its lines carry only account ids the validator resolved in the
--       book's own chart, with dr and cr both present (0 for the empty side).
--   D6  migrationRunId is accepted only once C14b-4 replaces fn_mfin_import_center_job_params; until then it is refused.
--       asOfDate and bookCode are for opening-tb only; the six other types pick their book themselves, as before.
--   D7  No change to the six existing types' behaviour: their branch of stage and commit is C14's, line for line.
--
-- Schema: mfin, admin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_bad text; v_n int;
begin
  -- C14, C14b-1, C14b-0 live; this file not yet.
  if to_regprocedure('mfin.fn_mfin_import_stage(jsonb)') is null or to_regclass('mfin.import_mapping') is null then
    raise exception 'C14b-3 preflight: C14 and C14b-1 must be applied. Nothing was changed.';
  end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_post_opening_balances(jsonb)', 'execute') then
    raise exception 'C14b-3 preflight: C14b-0 is not applied (clients can still call fn_mfin_post_opening_balances). Apply C14b-0 first. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_import_tb_check(bigint,uuid,date,jsonb)') is not null or to_regprocedure('mfin.fn_mfin_post_opening_balances_staged(jsonb)') is not null
     or exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'import_stage_job' and column_name = 'as_of_date') then
    raise exception 'C14b-3 preflight: already applied. Nothing was changed.';
  end if;

  -- The six bodies this file replaces are exactly C14's and C14b-1's (as applied).
  select string_agg(x.sig || ' (' || coalesce(md5(p.prosrc), 'missing') || ')', ', ') into v_bad
  from (values ('mfin.fn_mfin_import_stage(jsonb)', 'c5e7b216bdcee5e655ddc57bd47085f0'),
               ('mfin.fn_mfin_import_commit(jsonb)', 'd8d9401bb4b857701ea34273ee30fdb0'),
               ('mfin.fn_mfin_import_center_screen(text)', 'eccd7e361b237e356a16e2798037204b'),
               ('mfin.fn_mfin_import_center_job_json(uuid)', 'fa25d3a65b87b74e54fe4deb581681f2'),
               ('mfin.fn_mfin_import_mapping_problems(text,jsonb,jsonb)', '2e9e217591d828cd02f515a979876f1a'),
               ('mfin.fn_mfin_import_template(jsonb)', 'dba3b622059dc1ced8a08ef75f858d52')) as x(sig, want)
  left join pg_proc p on p.oid = to_regprocedure(x.sig)
  where md5(p.prosrc) is distinct from x.want;
  if v_bad is not null then raise exception 'C14b-3 preflight (drift): not the expected body: %. Nothing was changed.', v_bad; end if;

  -- The live posting function: the 20261013190000 body, and its privilege line exactly once.
  if (select md5(prosrc) from pg_proc where oid = 'mfin.fn_mfin_post_opening_balances(jsonb)'::regprocedure) <> 'bb015ca7c03c3a115657d71e440c4b35' then
    raise exception 'C14b-3 preflight (drift): fn_mfin_post_opening_balances is not the bb015ca7… body. Nothing was changed.';
  end if;
  select (length(prosrc) - length(replace(prosrc, 'v_org := mfin.fn_mfin_write_org(''MFIN_ADM_PERIOD'', ''CREATE'');', '')))
         / length('v_org := mfin.fn_mfin_write_org(''MFIN_ADM_PERIOD'', ''CREATE'');') into v_n
  from pg_proc where oid = 'mfin.fn_mfin_post_opening_balances(jsonb)'::regprocedure;
  if v_n <> 1 then raise exception 'C14b-3 preflight (drift): the privilege line occurs % time(s) in fn_mfin_post_opening_balances. Nothing was changed.', v_n; end if;

  -- The type constraints are C14's / C14b-1's.
  select string_agg(c.conname, ', ') into v_bad
  from pg_constraint c
  where c.conname in ('import_stage_job_import_type_check', 'import_preset_import_type_check', 'import_mapping_import_type_check')
    and pg_get_constraintdef(c.oid) <> 'CHECK ((import_type = ANY (ARRAY[''customer''::text, ''vendor''::text, ''project''::text, ''account''::text, ''open-ar''::text, ''open-ap''::text])))';
  if v_bad is not null or (select count(*) from pg_constraint where conname in ('import_stage_job_import_type_check', 'import_preset_import_type_check', 'import_mapping_import_type_check')) <> 3 then
    raise exception 'C14b-3 preflight (drift): import_type constraints differ: %. Nothing was changed.', coalesce(v_bad, 'missing');
  end if;
  if (select count(*) from admin.application_interface ai join admin.application a on a.application_id = ai.application_id
      where a.application_code = 'MFIN' and ai.interface_code = 'MFIN_ACC_JOURNAL' and ai.status) <> 1 then
    raise exception 'C14b-3 preflight: expected one active MFIN_ACC_JOURNAL interface. Nothing was changed.';
  end if;
  select string_agg(e.t || '.' || e.c, ', ') into v_bad
  from (values ('journal_entry', 'source_document_type'), ('journal_entry', 'reversal_journal_entry_id'), ('journal_entry', 'journal_number'),
               ('journal_entry', 'accounting_book_id'), ('account', 'control_account'), ('account', 'allow_posting'),
               ('accounting_period', 'status_code'), ('accounting_period', 'status'), ('accounting_book', 'fiscal_calendar_id')) as e(t, c)
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = e.t and ic.column_name = e.c);
  if v_bad is not null then raise exception 'C14b-3 preflight (schema drift): column(s) not found: mfin.%. Nothing was changed.', v_bad; end if;
  perform set_config('c14b3.journal_baseline', (select count(*) from mfin.journal_entry)::text, true);
end $$;

-- ============================================================================
-- PART 2 — Tables and constraints.
-- ============================================================================
alter table mfin.import_stage_job
  add column as_of_date date,
  add column accounting_book_id uuid references mfin.accounting_book (id),
  add column origin text not null default 'IMPORT_CENTER' check (origin in ('IMPORT_CENTER', 'GETTING_STARTED')),
  add column migration_run_id uuid,
  add column journal_entry_id uuid references mfin.journal_entry (id);
alter table mfin.import_stage_job drop constraint import_stage_job_import_type_check;
alter table mfin.import_stage_job add constraint import_stage_job_import_type_check
  check (import_type in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap', 'opening-tb'));
alter table mfin.import_stage_job add constraint chk_mfin_import_stage_job_tb_params
  check ((import_type = 'opening-tb') = (as_of_date is not null and accounting_book_id is not null));
alter table mfin.import_stage_job drop constraint chk_mfin_import_stage_job_state;
alter table mfin.import_stage_job add constraint chk_mfin_import_stage_job_state check (
    (status = 'STAGED' and committed_at is null and closed_at is null)
    or (status = 'COMMITTED' and committed_at is not null and committed_by is not null and commit_result is not null
        and (import_job_id is not null or journal_entry_id is not null))
    or (status in ('DISCARDED', 'EXPIRED', 'FAILED') and committed_at is null and closed_at is not null and btrim(coalesce(close_reason, '')) <> ''));
create index idx_mfin_import_stage_job_book on mfin.import_stage_job (accounting_book_id) where accounting_book_id is not null;
alter table mfin.import_preset drop constraint import_preset_import_type_check;
alter table mfin.import_preset add constraint import_preset_import_type_check
  check (import_type in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap', 'opening-tb'));
alter table mfin.import_mapping drop constraint import_mapping_import_type_check;
alter table mfin.import_mapping add constraint import_mapping_import_type_check
  check (import_type in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap', 'opening-tb'));

-- ============================================================================
-- PART 3 — Grants (D1): IMPORT on MFIN_ACC_JOURNAL, additive and ledgered.
-- ============================================================================
with wanted as (
  select r.role_id, ai.interface_id, p.privilege_id
  from admin.role r cross join admin.privilege p
  join admin.application_interface ai on ai.status = true and ai.interface_code = 'MFIN_ACC_JOURNAL'
  join admin.application a on a.application_id = ai.application_id and a.application_code = 'MFIN' and a.status = true
  where r.role_code::text in ('OWNER', 'ACCOUNTANT', 'MFIN_ADMIN', 'FINAD') and p.privilege_code::text = 'IMPORT'
),
missing as (select w.* from wanted w where not exists (select 1 from admin.role_interface_privilege rip
            where rip.role_id = w.role_id and rip.interface_id = w.interface_id and rip.privilege_id = w.privilege_id)),
inserted as (
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select role_id, interface_id, privilege_id, 'ALLOW', true from missing returning role_id, interface_id, privilege_id)
insert into mfin.migration_grant_ledger (migration_code, role_id, interface_id, privilege_id)
select 'C14b3', role_id, interface_id, privilege_id from inserted;

-- ============================================================================
-- PART 4 — New internal functions.
-- ============================================================================
create or replace function mfin.fn_mfin_import_center_field_spec(p_type text)
returns table (field_key text, required boolean, max_length integer, kind text)
language sql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select s.field_key, s.required, s.max_length, s.kind from mfin.fn_mfin_import_field_spec(p_type) s where p_type <> 'opening-tb'
  union all
  select t.k, t.r, t.m, t.kind from (values ('accountCode', true, 30, 'reference', 1), ('debit', false, 30, 'amount', 2), ('credit', false, 30, 'amount', 3))
    as t(k, r, m, kind, o) where p_type = 'opening-tb'
$function$;
revoke all on function mfin.fn_mfin_import_center_field_spec(text) from public, anon, authenticated;

-- Job parameters (D2, D6). C14b-4 replaces this function to accept migration runs.
create or replace function mfin.fn_mfin_import_center_job_params(p_type text, p_payload jsonb, p_org bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_origin text; v_date date; v_book uuid;
begin
  v_origin := upper(coalesce(nullif(btrim(coalesce(p_payload->>'origin', '')), ''), 'IMPORT_CENTER'));
  if v_origin not in ('IMPORT_CENTER', 'GETTING_STARTED') then
    raise exception 'origin must be IMPORT_CENTER or GETTING_STARTED.' using errcode = 'invalid_parameter_value';
  end if;
  if nullif(p_payload->>'migrationRunId', '') is not null then
    raise exception 'Migration runs are not available yet (C14b-4).' using errcode = 'invalid_parameter_value';
  end if;
  if p_type <> 'opening-tb' then
    if nullif(p_payload->>'asOfDate', '') is not null or nullif(p_payload->>'bookCode', '') is not null then
      raise exception 'asOfDate and bookCode apply to opening-tb only; % rows pick their book themselves.', p_type using errcode = 'invalid_parameter_value';
    end if;
    return jsonb_build_object('origin', v_origin);
  end if;
  v_date := nullif(p_payload->>'asOfDate', '')::date;
  if v_date is null then
    raise exception 'Give the cut-over date (asOfDate): the day the balances are as of.' using errcode = 'null_value_not_allowed';
  end if;
  if v_date > current_date then raise exception 'The cut-over date cannot be in the future.' using errcode = 'invalid_parameter_value'; end if;
  v_book := mfin.fn_mfin_resolve_book(p_org, p_payload->>'bookCode');
  if v_book is null then raise exception 'This organization has no accounting book. Run MFIN setup first.' using errcode = 'P0002'; end if;
  return jsonb_build_object('origin', v_origin, 'asOfDate', v_date, 'bookId', v_book);
end;
$function$;
revoke all on function mfin.fn_mfin_import_center_job_params(text, jsonb, bigint) from public, anon, authenticated;

-- The opening-tb validator (D3, D4). Rows are already normalised (trimmed, empty values dropped).
create or replace function mfin.fn_mfin_import_tb_check(p_org bigint, p_book uuid, p_as_of date, p_rows jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_le uuid; v_bad text; v_period_code text;
  r record; v_issues jsonb; v_code text; a record; v_acct uuid; v_dr numeric; v_cr numeric; v_seen uuid[] := '{}';
  v_out jsonb := '[]'::jsonb; v_valid int := 0; v_rejected int := 0; v_amounts int := 0; v_job jsonb := '[]'::jsonb;
begin
  select ab.legal_entity_id into v_le from mfin.accounting_book ab where ab.id = p_book and ab.organization_id = p_org;
  if v_le is null then raise exception 'Internal: book % is not organization %''s.', p_book, p_org; end if;
  select string_agg(distinct k, ', ') into v_bad
  from jsonb_array_elements(p_rows) x, jsonb_object_keys(x) k where k not in ('accountCode', 'debit', 'credit');
  if v_bad is not null then
    raise exception 'The rows contain field(s) this import does not accept: %.', v_bad using errcode = 'invalid_parameter_value';
  end if;

  for r in select value as v, ordinality as n from jsonb_array_elements(p_rows) with ordinality loop
    v_issues := '[]'::jsonb; v_code := r.v->>'accountCode'; v_acct := null; v_dr := 0; v_cr := 0;
    if v_code is null then
      v_issues := v_issues || mfin.fn_mfin_import_issue('REQUIRED_VALUE_MISSING', 'accountCode', 'accountCode is required.');
    elsif length(v_code) > 30 then
      v_issues := v_issues || mfin.fn_mfin_import_issue('VALUE_TOO_LONG', 'accountCode', format('accountCode allows 30 characters; this row has %s.', length(v_code)));
    elsif v_code = '3900' then
      v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'accountCode', '3900 Opening Balance Equity is calculated, not entered.');
    else
      select x.id, x.account_code, x.control_account, x.status, x.allow_posting into a
      from mfin.account x join mfin.chart_of_accounts c on c.id = x.chart_of_accounts_id
      where c.legal_entity_id = v_le and upper(x.account_code) = upper(v_code)
      order by (x.status = 'ACTIVE') desc limit 1;
      if a.id is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'accountCode', format('Unknown account %s in this book''s chart of accounts.', v_code));
      elsif coalesce(a.control_account, false) then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'accountCode',
          format('%s is a control account. Receivables and payables come from the open invoices and bills, not the trial balance.', a.account_code));
      elsif a.status <> 'ACTIVE' or not coalesce(a.allow_posting, false) then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'accountCode',
          format('%s is a heading or inactive; put the balance on the accounts under it.', a.account_code));
      elsif a.id = any (v_seen) then
        v_issues := v_issues || mfin.fn_mfin_import_issue('DUPLICATE_IN_FILE', 'accountCode', format('Account %s appears more than once in this file.', a.account_code));
      else
        v_seen := v_seen || a.id;
        v_acct := a.id;
      end if;
    end if;
    begin
      v_dr := coalesce(nullif(r.v->>'debit', '')::numeric, 0);
      v_cr := coalesce(nullif(r.v->>'credit', '')::numeric, 0);
      if v_dr < 0 or v_cr < 0 or (v_dr <> 0 and v_cr <> 0) then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'debit', 'A balance is a debit or a credit, positive, not both.');
      end if;
    exception when others then
      v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'debit', 'debit and credit must be numbers without currency symbols or thousands separators.');
      v_dr := 0; v_cr := 0;
    end;
    if jsonb_array_length(v_issues) > 0 then v_rejected := v_rejected + 1;
    else v_valid := v_valid + 1; if v_dr <> 0 or v_cr <> 0 then v_amounts := v_amounts + 1; end if;
    end if;
    v_out := v_out || jsonb_build_array(jsonb_build_object('rowNumber', r.n, 'key', v_code,
               'status', case when jsonb_array_length(v_issues) > 0 then 'REJECTED' else 'VALID' end, 'issues', v_issues,
               'accountId', case when jsonb_array_length(v_issues) = 0 then v_acct end, 'debit', v_dr, 'credit', v_cr));
  end loop;

  if exists (select 1 from mfin.journal_entry je where je.accounting_book_id = p_book and je.source_document_type = 'OPENING_BALANCE'
             and je.reversal_journal_entry_id is null and je.journal_number not like '%-REV') then
    v_job := v_job || jsonb_build_array(jsonb_build_object('code', 'OPENING_BALANCE_EXISTS',
               'message', 'Opening balances are already posted for this book. Reverse that journal (Journals → Reverse) to replace them.'));
  end if;
  select ap.status_code into v_period_code
  from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE'
  where ab.id = p_book and p_as_of between ap.start_date and ap.end_date limit 1;
  if v_period_code is distinct from 'OPEN' then
    v_job := v_job || jsonb_build_array(jsonb_build_object('code', 'PERIOD_NOT_OPEN',
               'message', format('The accounting period covering %s is %s; opening balances post only into an OPEN period.', p_as_of, coalesce(v_period_code, 'missing'))));
  end if;
  if v_rejected = 0 and v_amounts = 0 then
    v_job := v_job || jsonb_build_array(jsonb_build_object('code', 'NOTHING_TO_POST', 'message', 'Every balance in the file is zero.'));
  end if;
  return jsonb_build_object('total', jsonb_array_length(p_rows), 'valid', v_valid, 'rejected', v_rejected, 'rows', v_out, 'jobIssues', v_job);
end;
$function$;
revoke all on function mfin.fn_mfin_import_tb_check(bigint, uuid, date, jsonb) from public, anon, authenticated;

-- The private copy of the LIVE posting function (D5): one substitution, its privilege line.
do $$
declare v_def text; v_old text := 'v_org := mfin.fn_mfin_write_org(''MFIN_ADM_PERIOD'', ''CREATE'');';
begin
  v_def := pg_get_functiondef('mfin.fn_mfin_post_opening_balances(jsonb)'::regprocedure);
  if (length(v_def) - length(replace(v_def, 'FUNCTION mfin.fn_mfin_post_opening_balances(', ''))) / length('FUNCTION mfin.fn_mfin_post_opening_balances(') <> 1
     or (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 then
    raise exception 'C14b-3: the live definition of fn_mfin_post_opening_balances is not as expected.';
  end if;
  v_def := replace(v_def, 'FUNCTION mfin.fn_mfin_post_opening_balances(', 'FUNCTION mfin.fn_mfin_post_opening_balances_staged(');
  execute replace(v_def, v_old, 'v_org := mfin.fn_mfin_write_org(''MFIN_ADM_IMPORT'', ''IMPORT'');');
end $$;
revoke all on function mfin.fn_mfin_post_opening_balances_staged(jsonb) from public, anon, authenticated;
comment on function mfin.fn_mfin_post_opening_balances_staged(jsonb) is
  'C14b-3: the live fn_mfin_post_opening_balances (md5 bb015ca7…) with its privilege line changed to IMPORT on MFIN_ADM_IMPORT. Internal: called only by fn_mfin_import_commit with validated lines.';

-- ============================================================================
-- PART 5 — Replaced functions.
-- ============================================================================
create or replace function mfin.fn_mfin_import_center_screen(p_type text)
returns text
language sql
immutable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select case p_type when 'customer' then 'MFIN_MI_CUSTOMER' when 'vendor' then 'MFIN_MO_VENDOR'
                     when 'project' then 'MFIN_ADM_PROJECT' when 'account' then 'MFIN_ADM_COA'
                     when 'open-ar' then 'MFIN_MI_INVOICE' when 'open-ap' then 'MFIN_MO_INVOICE'
                     when 'opening-tb' then 'MFIN_ACC_JOURNAL' end
$function$;

create or replace function mfin.fn_mfin_import_center_job_json(p_job uuid)
returns jsonb
language sql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select jsonb_build_object('jobId', j.id, 'organizationId', j.organization_id, 'importType', j.import_type, 'status', j.status,
           'fileName', j.file_name, 'fileSha256', j.file_sha256, 'contentSha256', j.content_sha256, 'requestId', j.request_id,
           'total', j.total_rows, 'valid', j.valid_rows, 'rejected', j.rejected_rows,
           'stagedAt', j.staged_at, 'stagedBy', j.staged_by, 'expiresAt', j.expires_at,
           'expired', j.status = 'STAGED' and now() > j.expires_at,
           'canCommit', j.status = 'STAGED' and now() <= j.expires_at and j.rejected_rows = 0,
           'committedAt', j.committed_at, 'committedBy', j.committed_by, 'importJobId', j.import_job_id,
           'closedAt', j.closed_at, 'closedBy', j.closed_by, 'closeReason', j.close_reason,
           'origin', j.origin, 'asOfDate', j.as_of_date, 'bookCode', (select to_jsonb(ab) ->> 'book_code' from mfin.accounting_book ab where ab.id = j.accounting_book_id),
           'migrationRunId', j.migration_run_id, 'journalEntryId', j.journal_entry_id)
  from mfin.import_stage_job j where j.id = p_job
$function$;

create or replace function mfin.fn_mfin_import_mapping_problems(p_type text, p_mapping jsonb, p_transforms jsonb)
returns text[]
language plpgsql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare
  v text[] := '{}';
  v_keys text[];
  v_t jsonb := coalesce(p_transforms, '{}'::jsonb);
  r record;
  e record;
begin
  select array_agg(s.field_key) into v_keys from mfin.fn_mfin_import_center_field_spec(p_type) s;
  if p_type not in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap', 'opening-tb') or v_keys is null then
    return array[format('unknown record type "%s"', coalesce(p_type, ''))];
  end if;

  if p_mapping is null or jsonb_typeof(p_mapping) <> 'object' then
    v := v || 'mapping must be an object: field → list of source column names'::text;
  else
    if pg_column_size(p_mapping) > 32768 then v := v || 'mapping is larger than 32 KB'::text; end if;
    for r in select key, value from jsonb_each(p_mapping) loop
      if not r.key = any (v_keys) then v := v || format('mapping: "%s" is not a %s field', r.key, p_type); end if;
      if jsonb_typeof(r.value) <> 'array' or jsonb_array_length(r.value) not between 1 and 10 then
        v := v || format('mapping.%s must list 1 to 10 source column names', r.key);
      elsif exists (select 1 from jsonb_array_elements(r.value) x
                    where jsonb_typeof(x) <> 'string' or btrim(x #>> '{}') = '' or length(x #>> '{}') > 200) then
        v := v || format('mapping.%s: each source column name must be non-empty text of at most 200 characters', r.key);
      end if;
    end loop;
  end if;

  if jsonb_typeof(v_t) <> 'object' then
    return v || 'transforms must be an object'::text;
  end if;
  if pg_column_size(v_t) > 32768 then v := v || 'transforms is larger than 32 KB'::text; end if;
  for r in select key from jsonb_object_keys(v_t) as key
           where key not in ('dateFormat', 'numberFormat', 'signConvention', 'headerRow', 'constants', 'valueMaps') loop
    v := v || format('transforms: unknown key "%s"', r.key);
  end loop;
  if v_t ? 'dateFormat' and (jsonb_typeof(v_t->'dateFormat') <> 'string' or v_t->>'dateFormat' not in
       ('YYYY-MM-DD', 'DD-MM-YYYY', 'DD/MM/YYYY', 'MM/DD/YYYY', 'DD.MM.YYYY', 'DD-MMM-YYYY', 'D-MMM-YY')) then
    v := v || format('transforms.dateFormat "%s" is not one of YYYY-MM-DD, DD-MM-YYYY, DD/MM/YYYY, MM/DD/YYYY, DD.MM.YYYY, DD-MMM-YYYY, D-MMM-YY', v_t->>'dateFormat');
  end if;
  if v_t ? 'numberFormat' and (jsonb_typeof(v_t->'numberFormat') <> 'string' or v_t->>'numberFormat' not in
       ('PLAIN', 'COMMA_GROUPED', 'INDIAN_GROUPED', 'DECIMAL_COMMA')) then
    v := v || format('transforms.numberFormat "%s" is not one of PLAIN, COMMA_GROUPED, INDIAN_GROUPED, DECIMAL_COMMA', v_t->>'numberFormat');
  end if;
  if v_t ? 'signConvention' and (jsonb_typeof(v_t->'signConvention') <> 'string' or v_t->>'signConvention' not in
       ('AS_IS', 'NEGATIVE_IS_CREDIT', 'DR_CR_SUFFIX', 'PARENTHESES_NEGATIVE')) then
    v := v || format('transforms.signConvention "%s" is not one of AS_IS, NEGATIVE_IS_CREDIT, DR_CR_SUFFIX, PARENTHESES_NEGATIVE', v_t->>'signConvention');
  end if;
  if v_t ? 'headerRow' and (jsonb_typeof(v_t->'headerRow') <> 'number' or (v_t->>'headerRow') !~ '^[0-9]+$'
                            or (v_t->>'headerRow')::int not between 1 and 50) then
    v := v || 'transforms.headerRow must be a whole number from 1 to 50'::text;
  end if;
  if v_t ? 'constants' then
    if jsonb_typeof(v_t->'constants') <> 'object' then v := v || 'transforms.constants must be an object: field → value'::text;
    else
      for r in select key, value from jsonb_each(v_t->'constants') loop
        if not r.key = any (v_keys) then v := v || format('transforms.constants: "%s" is not a %s field', r.key, p_type); end if;
        if jsonb_typeof(r.value) <> 'string' or length(r.value #>> '{}') > 500 then
          v := v || format('transforms.constants.%s must be text of at most 500 characters', r.key);
        end if;
        if jsonb_typeof(p_mapping) = 'object' and p_mapping ? r.key then
          v := v || format('"%s" is both mapped and given a constant; choose one', r.key);
        end if;
      end loop;
    end if;
  end if;
  if v_t ? 'valueMaps' then
    if jsonb_typeof(v_t->'valueMaps') <> 'object' then v := v || 'transforms.valueMaps must be an object: field → { source value → value }'::text;
    else
      for r in select key, value from jsonb_each(v_t->'valueMaps') loop
        if not r.key = any (v_keys) then v := v || format('transforms.valueMaps: "%s" is not a %s field', r.key, p_type); end if;
        if jsonb_typeof(r.value) <> 'object' or (select count(*) from jsonb_object_keys(r.value)) > 500
           or exists (select 1 from jsonb_each(r.value) x where jsonb_typeof(x.value) <> 'string') then
          v := v || format('transforms.valueMaps.%s must map source values to text, at most 500 entries', r.key);
        end if;
      end loop;
    end if;
  end if;

  -- Every required field is mapped or given a constant. (coalesce: with no constants, jsonb_typeof is null, and a
  -- null condition would silently skip the problem.)
  for e in select s.field_key from mfin.fn_mfin_import_center_field_spec(p_type) s where s.required loop
    if not coalesce(jsonb_typeof(p_mapping) = 'object' and p_mapping ? e.field_key, false)
       and not coalesce(jsonb_typeof(v_t->'constants') = 'object' and (v_t->'constants') ? e.field_key, false) then
      v := v || format('required field "%s" is neither mapped nor given a constant', e.field_key);
    end if;
  end loop;
  return v;
end;
$function$;

create or replace function mfin.fn_mfin_import_template(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_type text; v_rows jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb), array['importType'], 'The template request');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_type := lower(nullif(btrim(coalesce(p_query->>'importType', '')), ''));
  if v_type is not null and v_type not in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap', 'opening-tb') then
    raise exception 'Unknown record type "%".', v_type using errcode = 'invalid_parameter_value';
  end if;
  select jsonb_agg(jsonb_build_object('importType', t.t,
           'fields', (select jsonb_agg(jsonb_build_object('key', s.field_key, 'required', s.required, 'maxLength', s.max_length, 'kind', s.kind) order by s.o)
                      from mfin.fn_mfin_import_center_field_spec(t.t) with ordinality as s(field_key, required, max_length, kind, o)),
           'csvHeader', (select string_agg(s.field_key, ',' order by s.o)
                         from mfin.fn_mfin_import_center_field_spec(t.t) with ordinality as s(field_key, required, max_length, kind, o)))
         order by t.o)
    into v_rows
  from unnest(array['customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap', 'opening-tb']) with ordinality as t(t, o)
  where v_type is null or t.t = v_type;
  return jsonb_build_object('templates', v_rows);
end;
$function$;

create or replace function mfin.fn_mfin_import_stage(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_type text;
  v_org bigint;
  v_actor uuid := auth.uid();
  v_rows jsonb;
  v_norm jsonb;
  v_hash text;
  v_file_hash text;
  v_file text;
  v_request uuid;
  v_job uuid;
  v_prev text;
  v_res jsonb;
  v_committed uuid;
  v_params jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload,
    array['importType', 'fileName', 'fileSha256', 'rows', 'requestId', 'asOfDate', 'bookCode', 'origin', 'migrationRunId'], 'The import');
  v_type := lower(btrim(coalesce(p_payload->>'importType', '')));
  v_org := mfin.fn_mfin_import_center_gate(v_type);
  v_params := mfin.fn_mfin_import_center_job_params(v_type, p_payload, v_org);

  v_rows := p_payload->'rows';
  if v_rows is null or jsonb_typeof(v_rows) <> 'array' then raise exception 'The rows must be a list.' using errcode = 'invalid_parameter_value'; end if;
  if jsonb_array_length(v_rows) = 0 then raise exception 'The file has no rows to import.' using errcode = 'invalid_parameter_value'; end if;
  if jsonb_array_length(v_rows) > 5000 then
    raise exception 'At most 5,000 rows can be imported at once; this file has %. Split it.', jsonb_array_length(v_rows) using errcode = 'invalid_parameter_value';
  end if;
  if exists (select 1 from jsonb_array_elements(v_rows) r where jsonb_typeof(r) <> 'object') then
    raise exception 'Every row must be an object of field → value.' using errcode = 'invalid_parameter_value';
  end if;
  v_file := nullif(btrim(coalesce(p_payload->>'fileName', '')), '');
  if length(v_file) > 255 then raise exception 'The file name is longer than 255 characters.' using errcode = '23514'; end if;
  v_file_hash := lower(nullif(btrim(coalesce(p_payload->>'fileSha256', '')), ''));
  if v_file_hash is not null and v_file_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'fileSha256 must be the file''s SHA-256 as 64 hexadecimal characters.' using errcode = '23514';
  end if;
  v_request := nullif(p_payload->>'requestId', '')::uuid;

  -- Same caller, same requestId: the job already staged (C14 D8).
  if v_request is not null then
    select j.id into v_job from mfin.import_stage_job j
    where j.organization_id = v_org and j.staged_by = v_actor and j.request_id = v_request;
    if v_job is not null then
      return jsonb_build_object('outcome', 'STAGED', 'alreadyStaged', true) || mfin.fn_mfin_import_center_job_json(v_job);
    end if;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('mfin.import:' || v_org, 0));   -- C14 D10
  v_norm := mfin.fn_mfin_import_center_normalise(v_rows);
  v_hash := mfin.fn_mfin_import_center_content_hash(v_norm);                      -- C14 D3

  select j.id into v_committed from mfin.import_stage_job j
  where j.organization_id = v_org and j.import_type = v_type and j.content_sha256 = v_hash and j.status = 'COMMITTED';
  if v_committed is not null then                                                    -- C14 D4
    return mfin.fn_mfin_import_center_refuse(null, v_type, 'DUPLICATE_CONTENT',
      'This content was already imported (job ' || v_committed || '). Import creates records; it never imports the same file twice.',
      jsonb_build_object('contentSha256', v_hash, 'committedJobId', v_committed));
  end if;

  if v_type = 'opening-tb' then
    -- C14b-3: the opening-tb validator; a failing job rule refuses staging (D4).
    v_res := mfin.fn_mfin_import_tb_check(v_org, (v_params->>'bookId')::uuid, (v_params->>'asOfDate')::date, v_norm);
    if jsonb_array_length(v_res->'jobIssues') > 0 then
      return mfin.fn_mfin_import_center_refuse(null, v_type, v_res->'jobIssues'->0->>'code', v_res->'jobIssues'->0->>'message',
        jsonb_build_object('contentSha256', v_hash, 'jobIssues', v_res->'jobIssues', 'origin', v_params->>'origin'));
    end if;
  else
    -- Validate exactly as the live import does, as a dry run: nothing is written (C14 D11).
    v_prev := coalesce(current_setting('mfin.import_context', true), '');
    perform set_config('mfin.import_context', 'on', true);
    v_res := mfin.fn_mfin_import_stage_core(v_type, v_file, v_norm, true);
    perform set_config('mfin.import_context', v_prev, true);
  end if;

  insert into mfin.import_stage_job (organization_id, import_type, file_name, file_sha256, content_sha256, request_id,
                                     total_rows, valid_rows, rejected_rows, staged_by, expires_at,
                                     as_of_date, accounting_book_id, origin, migration_run_id)
  values (v_org, v_type, v_file, v_file_hash, v_hash, v_request, (v_res->>'total')::int, (v_res->>'valid')::int,
          (v_res->>'rejected')::int, v_actor, now() + interval '7 days',
          (v_params->>'asOfDate')::date, (v_params->>'bookId')::uuid, v_params->>'origin', (v_params->>'migrationRunId')::uuid)
  returning id into v_job;
  insert into mfin.import_stage_row (job_id, organization_id, row_number, row_key, payload, stage_status, stage_issues)
  select v_job, v_org, (r->>'rowNumber')::int, r->>'key', v_norm->((r->>'rowNumber')::int - 1), r->>'status', coalesce(r->'issues', '[]'::jsonb)
  from jsonb_array_elements(v_res->'rows') r;

  perform mfin.fn_mfin_log_audit_event('IMPORT_STAGED', 'import_stage_job', v_job,
    jsonb_build_object('importType', v_type, 'fileName', v_file, 'contentSha256', v_hash,
                       'total', v_res->'total', 'valid', v_res->'valid', 'rejected', v_res->'rejected')
    || jsonb_strip_nulls(jsonb_build_object('origin', v_params->>'origin', 'asOfDate', v_params->>'asOfDate', 'migrationRunId', v_params->>'migrationRunId')));

  return jsonb_build_object('outcome', 'STAGED', 'alreadyStaged', false) || mfin.fn_mfin_import_center_job_json(v_job)
    || jsonb_build_object('rows', (select jsonb_agg(jsonb_build_object('rowNumber', (r->>'rowNumber')::int, 'key', r->>'key',
                                                                      'status', r->>'status', 'issues', r->'issues') order by (r->>'rowNumber')::int)
                                   from jsonb_array_elements(v_res->'rows') r));
end;
$function$;

create or replace function mfin.fn_mfin_import_commit(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_job uuid;
  v_type text;
  v_org bigint;
  v_actor uuid := auth.uid();
  j record;
  v_norm jsonb;
  v_prev text;
  v_res jsonb;
  v_failed boolean := false;
  v_committed uuid;
  v_out jsonb;
  v_bad int;
  v_lines jsonb;
  v_post jsonb;
  v_err text;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['jobId'], 'The commit request');
  v_job := nullif(p_payload->>'jobId', '')::uuid;
  if v_job is null then raise exception 'A job is required.' using errcode = 'null_value_not_allowed'; end if;
  -- The privilege depends on the job's type; reading the type first reveals nothing (the gate below refuses
  -- a job of another organization exactly like a missing one).
  select import_type into v_type from mfin.import_stage_job where id = v_job;
  v_org := mfin.fn_mfin_import_center_gate(coalesce(v_type, 'customer'));

  perform pg_advisory_xact_lock(hashtextextended('mfin.import:' || v_org, 0));   -- C14 D10
  select * into j from mfin.import_stage_job where id = v_job for update;
  if j.id is null or j.organization_id <> v_org then
    raise exception 'That import does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;

  if j.status = 'COMMITTED' then                                                     -- C14 D8
    return j.commit_result || jsonb_build_object('alreadyCommitted', true);
  end if;
  if j.status <> 'STAGED' then
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'NOT_STAGED',
      format('This import is %s, so it cannot be committed. Stage the file again.', j.status));
  end if;
  if now() > j.expires_at then                                                       -- C14 D5
    update mfin.import_stage_job set status = 'EXPIRED', closed_at = now(), closed_by = v_actor,
           close_reason = 'Expired: staged ' || to_char(j.staged_at at time zone 'UTC', 'YYYY-MM-DD HH24:MI "UTC"') || ', not committed within 7 days.'
     where id = v_job;
    update mfin.import_stage_row set payload = null where job_id = v_job;
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'EXPIRED',
      'This import was staged more than 7 days ago and has expired. Stage the file again.');
  end if;
  select k.id into v_committed from mfin.import_stage_job k
  where k.organization_id = v_org and k.import_type = j.import_type and k.content_sha256 = j.content_sha256 and k.status = 'COMMITTED';
  if v_committed is not null then                                                    -- C14 D4
    update mfin.import_stage_job set status = 'FAILED', closed_at = now(), closed_by = v_actor,
           close_reason = 'The same content was already committed by job ' || v_committed || '.'
     where id = v_job;
    update mfin.import_stage_row set payload = null where job_id = v_job;
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'DUPLICATE_CONTENT',
      'This content was already imported (job ' || v_committed || '). Import creates records; it never imports the same file twice.',
      jsonb_build_object('committedJobId', v_committed));
  end if;

  select coalesce(jsonb_agg(r.payload order by r.row_number), '[]'::jsonb) into v_norm from mfin.import_stage_row r where r.job_id = v_job;
  if mfin.fn_mfin_import_center_content_hash(v_norm) <> j.content_sha256 then
    raise exception 'Internal: the staged rows of import % no longer match their content hash.', v_job;
  end if;

  if j.import_type = 'opening-tb' then
    -- C14b-3: re-check rows and job against current data, then post one journal through the copy of the live function.
    v_res := mfin.fn_mfin_import_tb_check(v_org, j.accounting_book_id, j.as_of_date, v_norm);
    if (v_res->>'rejected')::int > 0 or jsonb_array_length(v_res->'jobIssues') > 0 then
      v_out := (select jsonb_agg(jsonb_build_object('rowNumber', (r->>'rowNumber')::int, 'key', r->>'key',
                   'status', case when r->>'status' = 'VALID' then 'NOT_COMMITTED' else r->>'status' end,
                   'issues', case when r->>'status' = 'VALID'
                                  then jsonb_build_array(jsonb_build_object('code', 'NOT_COMMITTED', 'fieldKey', null,
                                         'message', 'This row is valid but was not posted because the import failed its checks.'))
                                  else r->'issues' end) order by (r->>'rowNumber')::int)
                from jsonb_array_elements(v_res->'rows') r);
      update mfin.import_stage_row s set commit_status = x->>'status', commit_issues = x->'issues', record_id = null, payload = null
        from jsonb_array_elements(v_out) x where s.job_id = v_job and s.row_number = (x->>'rowNumber')::int;
      update mfin.import_stage_job set status = 'FAILED', closed_at = now(), closed_by = v_actor,
             close_reason = coalesce(v_res->'jobIssues'->0->>'message', format('Commit re-validation failed: %s row(s) rejected; nothing was posted.', v_res->>'rejected'))
       where id = v_job;
      return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, coalesce(v_res->'jobIssues'->0->>'code', 'VALIDATION_FAILED'),
        coalesce(v_res->'jobIssues'->0->>'message', format('%s row(s) failed when re-checked against current data. Nothing was posted.', v_res->>'rejected')),
        jsonb_build_object('rows', v_out, 'jobIssues', v_res->'jobIssues'));
    end if;
    select coalesce(jsonb_agg(jsonb_build_object('a', r->>'accountId', 'dr', (r->>'debit')::numeric, 'cr', (r->>'credit')::numeric, 'd', 'Opening balance')
                                order by (r->>'rowNumber')::int), '[]'::jsonb)
      into v_lines
    from jsonb_array_elements(v_res->'rows') r where (r->>'debit')::numeric <> 0 or (r->>'credit')::numeric <> 0;
    begin
      v_post := mfin.fn_mfin_post_opening_balances_staged(jsonb_build_object('asOfDate', j.as_of_date,
                  'bookCode', (select to_jsonb(ab) ->> 'book_code' from mfin.accounting_book ab where ab.id = j.accounting_book_id), 'lines', v_lines));
    exception when others then
      v_err := sqlerrm;   -- nothing was posted
    end;
    if v_err is not null then
      update mfin.import_stage_row set commit_status = 'FAILED',
             commit_issues = jsonb_build_array(jsonb_build_object('code', 'WRITE_FAILED', 'fieldKey', null, 'message', v_err)), payload = null
       where job_id = v_job;
      update mfin.import_stage_job set status = 'FAILED', closed_at = now(), closed_by = v_actor, close_reason = 'Posting failed: ' || v_err where id = v_job;
      return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'POSTING_FAILED', 'The opening balance could not be posted: ' || v_err);
    end if;
    update mfin.import_stage_row set commit_status = 'CREATED', commit_issues = '[]'::jsonb, record_id = (v_post->>'journalEntryId')::uuid, payload = null
     where job_id = v_job;
    v_out := jsonb_build_object('outcome', 'COMMITTED', 'jobId', v_job, 'importType', j.import_type, 'status', 'COMMITTED',
               'journalEntryId', v_post->'journalEntryId', 'journalNumber', v_post->'journalNumber', 'asOfDate', j.as_of_date,
               'openingEquityNet', v_post->'openingEquityNet', 'total', j.total_rows, 'created', 1, 'alreadyCommitted', false);
    update mfin.import_stage_job set status = 'COMMITTED', committed_at = now(), committed_by = v_actor,
           journal_entry_id = (v_post->>'journalEntryId')::uuid, commit_result = v_out - 'alreadyCommitted'
     where id = v_job;
    perform mfin.fn_mfin_log_audit_event('IMPORT_COMMITTED', 'import_stage_job', v_job,
      jsonb_build_object('importType', j.import_type, 'contentSha256', j.content_sha256, 'journalEntryId', v_post->'journalEntryId',
                         'journalNumber', v_post->'journalNumber', 'asOfDate', j.as_of_date, 'origin', j.origin)
      || jsonb_strip_nulls(jsonb_build_object('migrationRunId', j.migration_run_id)));
    return v_out;
  end if;

  -- Re-validate every row against current data and write them, all or none (C14 D7).
  v_prev := coalesce(current_setting('mfin.import_context', true), '');
  begin
    perform set_config('mfin.import_context', 'on', true);
    v_res := mfin.fn_mfin_import_stage_core(j.import_type, j.file_name, v_norm, false);
    perform set_config('mfin.import_context', v_prev, true);
    if coalesce((v_res->>'rejected')::int, 0) + coalesce((v_res->>'failed')::int, 0) > 0
       or coalesce((v_res->>'created')::int, 0) <> j.total_rows then
      raise exception using errcode = 'P0001', message = 'c14-nothing-committed';
    end if;
  exception when raise_exception then
    if sqlerrm <> 'c14-nothing-committed' then raise; end if;
    v_failed := true;   -- every write of this attempt, including the live import's own history rows, is undone
  end;

  if v_failed then
    v_out := (select jsonb_agg(jsonb_build_object('rowNumber', (r->>'rowNumber')::int, 'key', r->>'key',
                 'status', case when r->>'status' = 'CREATED' then 'NOT_COMMITTED' else r->>'status' end,
                 'issues', case when r->>'status' = 'CREATED'
                                then jsonb_build_array(jsonb_build_object('code', 'NOT_COMMITTED', 'fieldKey', null,
                                       'message', 'This row is valid but was not written because other rows failed.'))
                                else r->'issues' end) order by (r->>'rowNumber')::int)
              from jsonb_array_elements(v_res->'rows') r);
    update mfin.import_stage_row s
       set commit_status = x->>'status', commit_issues = x->'issues', record_id = null, payload = null
      from jsonb_array_elements(v_out) x where s.job_id = v_job and s.row_number = (x->>'rowNumber')::int;
    v_bad := coalesce((v_res->>'rejected')::int, 0) + coalesce((v_res->>'failed')::int, 0);
    update mfin.import_stage_job set status = 'FAILED', closed_at = now(), closed_by = v_actor,
           close_reason = format('Commit re-validation failed: %s of %s row(s) rejected or failed; nothing was written.', v_bad, j.total_rows)
     where id = v_job;
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'VALIDATION_FAILED',
      format('%s of %s row(s) failed when re-checked against current data. Nothing was imported.', v_bad, j.total_rows),
      jsonb_build_object('rows', v_out, 'rejected', (v_res->>'rejected')::int, 'failed', (v_res->>'failed')::int));
  end if;

  update mfin.import_stage_row s
     set commit_status = 'CREATED', commit_issues = '[]'::jsonb, record_id = (x->>'recordId')::uuid, payload = null
    from jsonb_array_elements(v_res->'rows') x where s.job_id = v_job and s.row_number = (x->>'rowNumber')::int;
  v_out := jsonb_build_object('outcome', 'COMMITTED', 'jobId', v_job, 'importType', j.import_type, 'status', 'COMMITTED',
             'importJobId', v_res->'jobId', 'total', j.total_rows, 'created', (v_res->>'created')::int,
             'rows', (select jsonb_agg(jsonb_build_object('rowNumber', (r->>'rowNumber')::int, 'key', r->>'key',
                                                          'status', 'CREATED', 'recordId', r->'recordId') order by (r->>'rowNumber')::int)
                      from jsonb_array_elements(v_res->'rows') r),
             'alreadyCommitted', false);
  update mfin.import_stage_job set status = 'COMMITTED', committed_at = now(), committed_by = v_actor,
         import_job_id = (v_res->>'jobId')::uuid, commit_result = v_out - 'alreadyCommitted'
   where id = v_job;
  perform mfin.fn_mfin_log_audit_event('IMPORT_COMMITTED', 'import_stage_job', v_job,
    jsonb_build_object('importType', j.import_type, 'contentSha256', j.content_sha256, 'created', (v_res->>'created')::int,
                       'importJobId', v_res->'jobId')
    || jsonb_strip_nulls(jsonb_build_object('migrationRunId', j.migration_run_id)));
  return v_out;
end;
$function$;

comment on function mfin.fn_mfin_import_stage(jsonb) is
  'C14 / C14b-3: validate an import file exactly as the live import does (opening-tb: by fn_mfin_import_tb_check) and stage it (IMPORT on MFIN_ADM_IMPORT and on the record type''s screen). Writes no business record and no journal. Refuses content already committed.';
comment on function mfin.fn_mfin_import_commit(jsonb) is
  'C14 / C14b-3: re-validate a staged import against current data and write every row, or none; opening-tb posts one journal through fn_mfin_post_opening_balances_staged. Idempotent on a committed job. Refuses expired jobs and content already committed.';

-- ============================================================================
-- PART 6 — Closing assertions.
-- ============================================================================
do $$
declare v_bad text;
begin
  if (select count(*) from mfin.journal_entry)::text <> current_setting('c14b3.journal_baseline') then raise exception 'Journal tables changed during C14b-3.'; end if;
  if (select replace(prosrc, 'v_org := mfin.fn_mfin_write_org(''MFIN_ADM_IMPORT'', ''IMPORT'');', 'v_org := mfin.fn_mfin_write_org(''MFIN_ADM_PERIOD'', ''CREATE'');')
      from pg_proc where oid = 'mfin.fn_mfin_post_opening_balances_staged(jsonb)'::regprocedure)
     is distinct from (select prosrc from pg_proc where oid = 'mfin.fn_mfin_post_opening_balances(jsonb)'::regprocedure) then
    raise exception 'fn_mfin_post_opening_balances_staged is not the live body with the one substitution.';
  end if;
  select string_agg(p.oid::regprocedure::text, ', ') into v_bad
  from pg_proc p
  where p.oid in (to_regprocedure('mfin.fn_mfin_import_center_field_spec(text)'), to_regprocedure('mfin.fn_mfin_import_center_job_params(text,jsonb,bigint)'),
                  to_regprocedure('mfin.fn_mfin_import_tb_check(bigint,uuid,date,jsonb)'), to_regprocedure('mfin.fn_mfin_post_opening_balances_staged(jsonb)'),
                  to_regprocedure('mfin.fn_mfin_import_center_screen(text)'), to_regprocedure('mfin.fn_mfin_import_center_job_json(uuid)'),
                  to_regprocedure('mfin.fn_mfin_import_mapping_problems(text,jsonb,jsonb)'))
    and (not p.prosecdef or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')
         or has_function_privilege('authenticated', p.oid, 'execute') or has_function_privilege('anon', p.oid, 'execute'));
  if v_bad is not null then raise exception 'Internal functions are client-executable or not SECURITY DEFINER: %.', v_bad; end if;
  select string_agg(p.oid::regprocedure::text, ', ') into v_bad
  from pg_proc p
  where p.oid in (to_regprocedure('mfin.fn_mfin_import_stage(jsonb)'), to_regprocedure('mfin.fn_mfin_import_commit(jsonb)'), to_regprocedure('mfin.fn_mfin_import_template(jsonb)'))
    and (not p.prosecdef or not has_function_privilege('authenticated', p.oid, 'execute') or has_function_privilege('anon', p.oid, 'execute'));
  if v_bad is not null then raise exception 'RPC attributes or grants are wrong on: %.', v_bad; end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_post_opening_balances(jsonb)', 'execute') then raise exception 'fn_mfin_post_opening_balances became client-executable.'; end if;
  select string_agg(r.role_code::text, ', ') into v_bad
  from admin.role r cross join admin.application_interface ai
  where r.role_code::text in ('OWNER', 'ACCOUNTANT', 'MFIN_ADMIN', 'FINAD') and ai.interface_code = 'MFIN_ACC_JOURNAL' and ai.status
    and not exists (select 1 from admin.role_interface_privilege rip join admin.privilege p on p.privilege_id = rip.privilege_id
                    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and p.privilege_code::text = 'IMPORT' and rip.status and rip.effect = 'ALLOW');
  if v_bad is not null then raise exception 'IMPORT on MFIN_ACC_JOURNAL is missing for: %.', v_bad; end if;
  if (select count(*) from mfin.fn_mfin_import_center_field_spec('opening-tb')) <> 3 then raise exception 'opening-tb field spec is wrong.'; end if;
  raise notice 'C14b-3 applied: opening-tb staged import (validator, private posting copy, %) new IMPORT grant(s) on MFIN_ACC_JOURNAL; no journal posted.',
    (select count(*) from mfin.migration_grant_ledger where migration_code = 'C14b3');
end $$;

notify pgrst, 'reload schema';

commit;
