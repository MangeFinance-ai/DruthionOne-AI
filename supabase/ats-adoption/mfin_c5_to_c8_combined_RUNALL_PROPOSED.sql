-- ============================================================================
-- COMBINED RUN-ONCE BUNDLE: C5 + C6 + C7 + C8
-- ============================================================================
-- This is a CONVENIENCE CONCATENATION of four already-reviewed proposed
-- files, pasted back to back in dependency order, for a single paste into
-- the Supabase SQL Editor. It changes nothing about their content — each
-- section below is byte-for-byte the file named in its banner. The files
-- of record, individually, with their own rollbacks, remain:
--   mfin_p5_01_bank_transfer_PROPOSED.sql
--   mfin_p6_01_posting_batch_review_PROPOSED.sql
--   mfin_p7a_01_bank_reconciliation_PROPOSED.sql (regenerated 2026-10-22 —
--     fixed a RLS policy bug: "organization_id = ANY ((select
--     fn_mfin_privileged_orgs(...)))" is the subquery form of ANY, which
--     expects each row to be a scalar; the subquery's one row is itself a
--     bigint[], so Postgres tried bigint = bigint[] and failed. Fixed to
--     apply ANY directly to the array-returning function call, matching
--     the pattern every other mfin RLS policy already uses live.)
--   mfin_p7a_02_test_fixture_amazon001_PROPOSED.sql
--
-- Each section is its own `begin; ... commit;` transaction (visible below),
-- so running this whole script applies all four as four separate
-- transactions, in order. If one section fails, everything BEFORE it in
-- this script has already committed and stays applied — sections after the
-- failure do not run. The SQL Editor's output will show you exactly which
-- section's NOTICE or ERROR you're looking at, because every section's own
-- closing assertions still fire and still name themselves.
--
-- Order matters: C7 (schema) must apply before C8 (data) — C8 does not
-- strictly require C7's new tables, but C7's bank_statement/
-- bank_statement_line lock-trigger and RLS normalization are meant to be
-- live before test data starts accumulating against those tables. C5 and
-- C6 are independent of C7/C8 and of each other; they're ordered first
-- simply because they were written first.
--
-- Rollback: apply the four rollback files in the REVERSE order (C8, C7,
-- C6, C5) — supabase/ats-adoption/rollbacks/mfin_p7a_02_..._rollback.sql,
-- then _p7a_01_..., then _p6_01_..., then _p5_01_....
-- ============================================================================


-- ############################################################################
-- SECTION C5 — mfin_p5_01_bank_transfer_PROPOSED.sql
-- ############################################################################

-- Druthion One / MFin Build Playbook P5 — deposit/transfer between cash and bank GL accounts.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p5_01_bank_transfer_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Playbook gap G7: "No deposit/transfer function: money parked in Undeposited
-- Funds cannot be moved to a bank GL account." Confirmed read-only against
-- production: no function anywhere in mfin does this.
--
-- Eligibility rule: both accounts must have account.reconciliation_required =
-- true. This is not a guess — it is the literal requirement in P5's own
-- prompt: "Each side becomes a reconcilable bank line." Confirmed read-only:
-- 1010 (Operating Bank Account) and 1040 (Undeposited Funds) both carry
-- reconciliation_required = true; 1020 (Cash in Hand) and 1000 (a non-
-- postable parent) do not, so they are correctly excluded — a transfer into
-- an account bank reconciliation doesn't track would contradict the whole
-- point of the function.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if MFIN_ACC_TRANSFER or
--           fn_mfin_create_bank_transfer already exist, or if
--           fn_mfin_write_journal/fn_mfin_resolve_book/fn_mfin_next_journal_number
--           are missing (this function is built entirely from them).
--   PART 2  mfin.fn_mfin_create_bank_transfer(p_header) — validates both
--           accounts (same chart of accounts/legal entity, reconciliation_required,
--           allow_posting, ACTIVE, distinct), builds a balanced two-line
--           journal (debit destination, credit source), posts it via
--           fn_mfin_write_journal (never touches journal_entry directly —
--           inherits the same posted-period guard and, now, the immutability
--           triggers from mfin_p2_04). Privilege-checked via fn_mfin_write_org
--           on MFIN_ACC_TRANSFER/CREATE.
--   PART 3  Register MFIN_ACC_TRANSFER under MFIN_ACCOUNTING, route
--           /mfin/accounting/transfer, display_order 45 (after Bank
--           Statements at 40 — confirmed live).
--   PART 4  Grants, matching file 03's Money Out row for the four new roles,
--           plus MFIN_ADMIN/FINAD (FULL_ACCESS) and AP_ADMIN (READ+DOWNLOAD,
--           matching its existing Money Out pattern).
--   PART 5  Closing assertions.
--
-- Schema: mfin, admin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_application_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  if v_application_id is null then raise exception 'The MFIN application row is missing or inactive. Nothing was changed.'; end if;

  if exists (select 1 from admin.application_interface where application_id = v_application_id and interface_code = 'MFIN_ACC_TRANSFER') then
    raise exception 'MFIN_ACC_TRANSFER already exists. Nothing was changed.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_create_bank_transfer') then
    raise exception 'mfin.fn_mfin_create_bank_transfer already exists. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_write_journal') then
    raise exception 'mfin.fn_mfin_write_journal not found. Re-verify before applying.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_resolve_book') then
    raise exception 'mfin.fn_mfin_resolve_book not found. Re-verify before applying.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_next_journal_number') then
    raise exception 'mfin.fn_mfin_next_journal_number not found. Re-verify before applying.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The function.
-- ============================================================================
create or replace function mfin.fn_mfin_create_bank_transfer(p_header jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_date date; v_desc text; v_book uuid; v_le uuid; v_chart uuid;
  v_from mfin.account; v_to mfin.account; v_amount numeric; v_number text; v_je uuid; v_lines jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_header, array['date', 'fromAccountCode', 'toAccountCode', 'amount', 'description', 'bookCode'], 'The transfer');
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_TRANSFER', 'CREATE');

  v_date := coalesce(nullif(p_header->>'date', '')::date, current_date);
  v_desc := nullif(btrim(coalesce(p_header->>'description', '')), '');
  if v_desc is null then raise exception 'A transfer needs a description.' using errcode = 'null_value_not_allowed'; end if;

  begin
    v_amount := (p_header->>'amount')::numeric;
  exception when others then
    raise exception 'The amount must be a number.' using errcode = 'invalid_parameter_value';
  end;
  if v_amount is null or v_amount <= 0 then
    raise exception 'The amount must be greater than zero.' using errcode = 'invalid_parameter_value';
  end if;

  v_book := mfin.fn_mfin_resolve_book(v_org, p_header->>'bookCode');
  if v_book is null then raise exception 'This organization has no accounting book. Run MFIN setup first.'; end if;
  select ab.legal_entity_id into v_le from mfin.accounting_book ab where ab.id = v_book;
  select c.id into v_chart from mfin.chart_of_accounts c where c.legal_entity_id = v_le and c.status = 'ACTIVE' order by c.created_at limit 1;
  if v_chart is null then raise exception 'This legal entity has no chart of accounts.'; end if;

  select a.* into v_from from mfin.account a
  where a.chart_of_accounts_id = v_chart and upper(a.account_code) = upper(btrim(coalesce(p_header->>'fromAccountCode', '')));
  if v_from.id is null then raise exception 'Unknown "from" account %.', p_header->>'fromAccountCode' using errcode = 'foreign_key_violation'; end if;

  select a.* into v_to from mfin.account a
  where a.chart_of_accounts_id = v_chart and upper(a.account_code) = upper(btrim(coalesce(p_header->>'toAccountCode', '')));
  if v_to.id is null then raise exception 'Unknown "to" account %.', p_header->>'toAccountCode' using errcode = 'foreign_key_violation'; end if;

  if v_from.id = v_to.id then
    raise exception 'The "from" and "to" accounts must be different.' using errcode = 'invalid_parameter_value';
  end if;

  if v_from.status <> 'ACTIVE' or not v_from.allow_posting or not coalesce(v_from.reconciliation_required, false) then
    raise exception 'Account % cannot be used as the "from" side of a transfer — it is not a reconcilable bank/cash account.', v_from.account_code
      using errcode = 'invalid_parameter_value';
  end if;
  if v_to.status <> 'ACTIVE' or not v_to.allow_posting or not coalesce(v_to.reconciliation_required, false) then
    raise exception 'Account % cannot be used as the "to" side of a transfer — it is not a reconcilable bank/cash account.', v_to.account_code
      using errcode = 'invalid_parameter_value';
  end if;

  v_lines := jsonb_build_array(
    jsonb_build_object('a', v_to.id,   'd', v_desc, 'dr', round(v_amount, 2), 'cr', 0, 'c', null, 'v', null, 'p', null),
    jsonb_build_object('a', v_from.id, 'd', v_desc, 'dr', 0, 'cr', round(v_amount, 2), 'c', null, 'v', null, 'p', null)
  );

  v_number := mfin.fn_mfin_next_journal_number(v_org, 'TRF', v_date);
  v_je := mfin.fn_mfin_write_journal(v_org, v_book, v_date, v_number, 'GL', 'BANK_TRANSFER', v_desc, v_lines, v_actor, false);

  return jsonb_build_object('journalEntryId', v_je, 'journalNumber', v_number, 'amount', v_amount,
    'fromAccountCode', v_from.account_code, 'toAccountCode', v_to.account_code);
end;
$function$;

comment on function mfin.fn_mfin_create_bank_transfer is
  'Fixes G7. Posts a balanced two-line journal moving money between two reconciliation_required accounts of the same legal entity/book (e.g. Undeposited Funds to a bank account). Both lines become reconcilable bank lines.';

revoke all on function mfin.fn_mfin_create_bank_transfer(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_create_bank_transfer(jsonb) to authenticated;

-- ============================================================================
-- PART 3 — Register the screen.
-- ============================================================================
do $$
declare v_application_id bigint; v_module_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  select module_id into v_module_id from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ACCOUNTING' and status = true;
  if v_module_id is null then raise exception 'MFIN has no active MFIN_ACCOUNTING module. Nothing was changed.'; end if;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name,
     interface_description, interface_type, route, component_key, is_navigable, display_order, status)
  values
    (v_application_id, v_module_id, null, 'MFIN_ACC_TRANSFER', 'Move Money Between Accounts',
     'Moves money between two bank or cash accounts of the same entity — for example, depositing money collected into Undeposited Funds into your bank account.',
     'PAGE', '/mfin/accounting/transfer', 'mfin.accounting.transfer', true, 45, true);
end $$;

-- ============================================================================
-- PART 4 — Grants.
-- ============================================================================
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'MFIN_ACC_TRANSFER'
join admin.privilege p on (
     (r.role_code in ('MFIN_ADMIN', 'FINAD') and p.privilege_code = 'FULL_ACCESS')
  or (r.role_code = 'AP_ADMIN' and p.privilege_code in ('READ', 'DOWNLOAD'))
  or (r.role_code in ('OWNER', 'ACCOUNTANT') and p.privilege_code in ('READ', 'CREATE', 'UPDATE', 'DOWNLOAD'))
  or (r.role_code in ('CONTROLLER', 'AUDITOR') and p.privilege_code in ('READ', 'DOWNLOAD'))
)
where r.role_code in ('MFIN_ADMIN', 'FINAD', 'AP_ADMIN', 'OWNER', 'ACCOUNTANT', 'CONTROLLER', 'AUDITOR');

-- ============================================================================
-- PART 5 — Closing assertions.
-- ============================================================================
do $$
declare v_count int; v_grant_count int;
begin
  select count(*) into v_count from admin.application_interface
  where interface_code = 'MFIN_ACC_TRANSFER' and status = true
    and component_key = 'mfin.accounting.transfer'
    and route = '/mfin/accounting/transfer';
  if v_count <> 1 then
    raise exception 'Expected exactly one active MFIN_ACC_TRANSFER interface, found %.', v_count;
  end if;

  select count(*) into v_grant_count from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id
  where ai.interface_code = 'MFIN_ACC_TRANSFER';
  raise notice 'MFIN_ACC_TRANSFER registered with % grant row(s). fn_mfin_create_bank_transfer created and executable by authenticated.', v_grant_count;
end $$;

notify pgrst, 'reload schema';

commit;


-- ############################################################################
-- SECTION C6 — mfin_p6_01_posting_batch_review_PROPOSED.sql
-- ############################################################################

-- Druthion One / MFin Build Playbook P6 — journal batch review (append-only sign-off).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p6_01_posting_batch_review_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- P6's prompt: a review/sign-off layer over the system-created posting_batch
-- rows, with NO change to posting_batch or any journal. Confirmed read-only
-- against production: posting_batch has exactly the shape the prompt
-- describes (one row per book/day/module, status_code POSTED); no review
-- table exists; fn_mfin_list_posting_batches/fn_mfin_get_posting_batch are
-- read-only and untouched by this file.
--
-- Maker-checker rule, exactly as specified: the reviewer must hold APPROVE on
-- MFIN_ACC_BATCH, and must NOT be the creator of every journal in the batch.
-- Learned from mfin_p2_04 (G2): grants alone don't guarantee immutability, so
-- posting_batch_review also gets a trigger blocking UPDATE/DELETE outright,
-- not just a lack of grants.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if mfin.posting_batch_review or
--           v_posting_batch_totals already exist.
--   PART 2  mfin.posting_batch_review — append-only. batch_id, organization_id,
--           outcome (REVIEWED/FLAGGED), note (required when FLAGGED),
--           reviewed_by, reviewed_at, rule_applied (records exactly which
--           maker-checker rule was checked, for audit — "reviewer_not_sole_creator"
--           today; a future rule gets its own name, not a reused one).
--   PART 3  Immutability trigger — blocks every UPDATE/DELETE unconditionally
--           (there is no legitimate exception, unlike journal_entry's
--           reversal-linking case).
--   PART 4  mfin.fn_mfin_review_posting_batch(p_batch_id, p_outcome, p_note) —
--           privilege-checked via fn_mfin_write_org on MFIN_ACC_BATCH/APPROVE,
--           then blocks if the caller is the created_by of every ACTIVE
--           journal_entry row in the batch, else inserts the review row.
--   PART 5  v_posting_batch_totals — journal count, total debit, total
--           credit, difference, the batch's accounting period status, and
--           the latest review outcome (if any) per batch.
--   PART 6  Grants and closing assertions.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
begin
  if exists (select 1 from information_schema.tables where table_schema = 'mfin' and table_name = 'posting_batch_review') then
    raise exception 'mfin.posting_batch_review already exists. Nothing was changed.';
  end if;
  if exists (select 1 from information_schema.views where table_schema = 'mfin' and table_name = 'v_posting_batch_totals') then
    raise exception 'mfin.v_posting_batch_totals already exists. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The table.
-- ============================================================================
create table mfin.posting_batch_review (
  id              uuid primary key default gen_random_uuid(),
  batch_id        uuid not null references mfin.posting_batch (id),
  organization_id bigint not null,
  outcome         text not null check (outcome in ('REVIEWED', 'FLAGGED')),
  note            text,
  rule_applied    text not null,
  reviewed_by     uuid not null,
  reviewed_at     timestamptz not null default now(),
  constraint chk_posting_batch_review_flagged_note check (outcome <> 'FLAGGED' or coalesce(btrim(note), '') <> '')
);

comment on table mfin.posting_batch_review is
  'Append-only sign-off on a posting_batch. Never updated or deleted — a correction is a new review row, same as a journal correction is a new reversal journal. Written only via fn_mfin_review_posting_batch.';

create index idx_mfin_posting_batch_review_batch on mfin.posting_batch_review (batch_id, reviewed_at desc);
create index idx_mfin_posting_batch_review_org on mfin.posting_batch_review (organization_id, reviewed_at desc);

-- ============================================================================
-- PART 3 — Immutability trigger. No exception — unlike journal_entry.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_posting_batch_review_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if tg_op = 'DELETE' then
    raise exception 'A batch review cannot be deleted. Record a new review instead.' using errcode = 'integrity_constraint_violation';
  else
    raise exception 'A batch review cannot be changed. Record a new review instead.' using errcode = 'integrity_constraint_violation';
  end if;
end;
$function$;

create trigger trg_mfin_guard_posting_batch_review_immutable
  before update or delete on mfin.posting_batch_review
  for each row execute function mfin.fn_mfin_guard_posting_batch_review_immutable();

-- ============================================================================
-- PART 4 — The write function.
-- ============================================================================
create or replace function mfin.fn_mfin_review_posting_batch(
  p_batch_id uuid,
  p_outcome  text,
  p_note     text default null
)
returns uuid
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_batch_org bigint;
  v_total_journals int; v_journals_not_by_actor int; v_id uuid;
begin
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BATCH', 'APPROVE');

  select pb.organization_id into v_batch_org from mfin.posting_batch pb where pb.id = p_batch_id;
  if v_batch_org is null then raise exception 'Unknown posting batch.' using errcode = 'foreign_key_violation'; end if;
  if v_batch_org <> v_org then raise exception 'That batch does not belong to the current organization.' using errcode = '42501'; end if;

  if upper(coalesce(p_outcome, '')) not in ('REVIEWED', 'FLAGGED') then
    raise exception 'Outcome must be REVIEWED or FLAGGED.' using errcode = 'invalid_parameter_value';
  end if;
  if upper(p_outcome) = 'FLAGGED' and coalesce(btrim(p_note), '') = '' then
    raise exception 'Flagging a batch needs a note explaining why.' using errcode = 'null_value_not_allowed';
  end if;

  select count(*) into v_total_journals from mfin.journal_entry je where je.posting_batch_id = p_batch_id and je.status = 'ACTIVE';
  select count(*) into v_journals_not_by_actor
  from mfin.journal_entry je where je.posting_batch_id = p_batch_id and je.status = 'ACTIVE' and je.created_by is distinct from v_actor;

  if v_total_journals > 0 and v_journals_not_by_actor = 0 then
    raise exception 'You created every journal in this batch. Someone else must review it.' using errcode = '42501';
  end if;

  insert into mfin.posting_batch_review (batch_id, organization_id, outcome, note, rule_applied, reviewed_by)
  values (p_batch_id, v_org, upper(p_outcome), p_note, 'reviewer_not_sole_creator', v_actor)
  returning id into v_id;

  return v_id;
end;
$function$;

comment on function mfin.fn_mfin_review_posting_batch is
  'Records a REVIEWED/FLAGGED sign-off on a posting_batch. Blocks if the caller created every journal in the batch (rule: reviewer_not_sole_creator). Never alters posting_batch or any journal.';

-- ============================================================================
-- PART 5 — The totals view.
-- ============================================================================
create view mfin.v_posting_batch_totals as
select
  pb.id as batch_id,
  pb.organization_id,
  pb.accounting_book_id,
  pb.batch_number,
  pb.batch_date,
  pb.source_module_code,
  pb.status_code,
  count(distinct je.id) as journal_count,
  coalesce(sum(jel.debit_amount), 0) as total_debit,
  coalesce(sum(jel.credit_amount), 0) as total_credit,
  coalesce(sum(jel.debit_amount), 0) - coalesce(sum(jel.credit_amount), 0) as difference,
  (select ap.status_code from mfin.journal_entry je2
     join mfin.accounting_period ap on ap.id = je2.accounting_period_id
    where je2.posting_batch_id = pb.id and je2.status = 'ACTIVE'
    order by je2.journal_date limit 1) as period_status,
  (select r.outcome from mfin.posting_batch_review r
    where r.batch_id = pb.id order by r.reviewed_at desc limit 1) as latest_review_outcome,
  (select r.reviewed_at from mfin.posting_batch_review r
    where r.batch_id = pb.id order by r.reviewed_at desc limit 1) as latest_review_at
from mfin.posting_batch pb
left join mfin.journal_entry je on je.posting_batch_id = pb.id and je.status = 'ACTIVE'
left join mfin.journal_entry_line jel on jel.journal_entry_id = je.id and jel.status = 'ACTIVE'
group by pb.id, pb.organization_id, pb.accounting_book_id, pb.batch_number, pb.batch_date, pb.source_module_code, pb.status_code;

comment on view mfin.v_posting_batch_totals is
  'One row per posting_batch: journal count, total debit/credit, difference (must be 0.00), the batch''s accounting period status, and its latest review outcome if any.';

-- ============================================================================
-- PART 6 — Grants and closing assertions.
-- ============================================================================
alter table mfin.posting_batch_review enable row level security;

create policy mfin_posting_batch_review_active_organization_only on mfin.posting_batch_review
  as restrictive for all to authenticated
  using (organization_id = admin.fn_caller_organization_id());

create policy mfin_posting_batch_review_must_change_password_guard on mfin.posting_batch_review
  as restrictive for all to authenticated
  using (not admin.fn_session_must_change_password());

create policy mfin_posting_batch_review_select on mfin.posting_batch_review
  as permissive for select to authenticated using (true);

revoke all on mfin.posting_batch_review from public, anon;
grant select on mfin.posting_batch_review to authenticated;
grant select on mfin.v_posting_batch_totals to authenticated;

revoke all on function mfin.fn_mfin_review_posting_batch(uuid, text, text) from public, anon;
grant execute on function mfin.fn_mfin_review_posting_batch(uuid, text, text) to authenticated;

do $$
declare v_diff numeric;
begin
  select coalesce(sum(abs(difference)), 0) into v_diff from mfin.v_posting_batch_totals;
  if v_diff <> 0 then
    raise notice 'v_posting_batch_totals shows a non-zero difference summed across batches (%). This is informational only — it reflects existing data, not something this migration caused — but worth the owner checking.', v_diff;
  end if;
end $$;

notify pgrst, 'reload schema';

commit;


-- ############################################################################
-- SECTION C7 — mfin_p7a_01_bank_reconciliation_PROPOSED.sql (FIXED)
-- ############################################################################

-- Druthion One / MFin Build Playbook P7A — Bank Reconciliation database layer.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p7a_01_bank_reconciliation_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- P7A's prompt: tables, constraints, triggers, security and the canonical GL
-- view for bank reconciliation. "Verify first" items confirmed read-only
-- against production before writing a line of DDL:
--   - mfin.bank_statement has no source_file_sha256/import_job_id column.
--   - No mfin.bank_reconciliation* object exists.
--   - account 1010 (Operating Bank Account): reconciliation_required = true,
--     control_account = false.
--   - mfin.import_job exists (id uuid, organization_id bigint) — the new FK
--     target for bank_statement.import_job_id.
--   - mfin.fn_mfin_assert_tenant_fk(organization_id, entity, id) and
--     mfin.fn_mfin_assert_entity_alignment(legal_entity_id, entity, id) and
--     mfin.fn_mfin_privileged_orgs(interface_codes[], privilege) all exist
--     and are reused here rather than re-implemented.
--   - There is NO synthetic test org yet ("Meridian" or similar) — fixture
--     creation was explicitly deferred in P2's report pending roles/grants,
--     and still hasn't happened. The "synthetic org has one PRIMARY book"
--     verify-first item cannot be satisfied because the org does not exist.
--     This file does not depend on that org existing (it only reads
--     existing structural facts — accounts, functions, columns), but no
--     test in this file can be *run* until a fixture org exists. Flagged
--     for the owner, not silently skipped.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- A DEVIATION FROM THE PROMPT, FLAGGED EXPLICITLY
-- ============================================================================
-- Step 6 of the prompt gates the new SELECT policy behind
-- fn_mfin_privileged_orgs(ARRAY['MFIN_ACC_BANK_RECON'], 'READ') as though
-- that interface already exists. It does not: mfin_p2_05's own comment says
-- "Bank Reconciliation (MFIN_ACC_BANK_RECON) — created in P7D." Gating RLS
-- on an interface nobody can yet hold a grant for would make every new
-- table unreadable by everyone until P7D, which would block P7B/P7C's own
-- development and testing. So this file registers MFIN_ACC_BANK_RECON now
-- (Part 6), using the exact OWNER/ACCOUNTANT/CONTROLLER/AUDITOR grant row
-- from file 03 (Role Journeys, section 2: "Bank Reconciliation
-- (MFIN_ACC_BANK_RECON) | R C U DL | R C U DL | R A DL | R DL"), plus
-- MFIN_ADMIN/FINAD FULL_ACCESS matching every other interface in this
-- program. P7D should NOT re-register this interface — it only needs to
-- build the screen against what's already live from this file.
--
-- ============================================================================
-- A SECOND DEVIATION, ALSO FLAGGED EXPLICITLY
-- ============================================================================
-- Read mfin.fn_mfin_assert_tenant_fk's actual body before trusting the
-- prompt's "reuse" instruction literally: it is a closed `case p_entity`
-- with branches for 'legal entity', 'customer', 'vendor', 'accounting book',
-- 'payment term', 'project', 'accounting period', 'account' — and an
-- explicit fail-closed `else raise exception 'Internal: no tenant rule
-- defined for entity kind %.'`. There is no branch for a bank statement
-- line or a journal entry line. Calling it with those labels, as a literal
-- reading of "reuse this" would do, would make every insert into
-- bank_reconciliation_match fail outright — not a security gap, but a
-- function that cannot be used.
--
-- Fixed the only honest way: PART 0 below adds two new branches to
-- fn_mfin_assert_tenant_fk ('bank statement line', 'journal entry line'),
-- with `create or replace function` carrying the ENTIRE existing body
-- forward verbatim (every prior branch, every comment, the fail-closed
-- else) plus the two additions. Nothing already live is removed or
-- reworded. fn_mfin_assert_entity_alignment is NOT touched — the inline
-- accounting_book_id match PART 7's triggers already do is strictly more
-- specific than that function's entity-level check would be (a book
-- implies its legal entity; matching the book is the stronger guarantee),
-- so adding a redundant, looser branch there would add risk without adding
-- protection.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 0  Extend mfin.fn_mfin_assert_tenant_fk (additive; see above).
--   PART 1  Preflight.
--   PART 2  ALTER mfin.bank_statement: + source_file_sha256, import_job_id;
--           UNIQUE (bank_account_id, source_file_sha256) WHERE NOT NULL.
--   PART 3  mfin.bank_reconciliation.
--   PART 4  mfin.bank_reconciliation_match.
--   PART 5  mfin.bank_reconciliation_adjustment.
--   PART 6  mfin.bank_reconciliation_event (insert-only).
--   PART 7  Tenant/entity/book alignment triggers (reusing
--           fn_mfin_assert_tenant_fk / fn_mfin_assert_entity_alignment).
--   PART 8  Immutability triggers — APPROVED reconciliations, CONFIRMED
--           matches, APPROVED adjustments, events; bank_statement and
--           bank_statement_line become read-only once referenced by an
--           APPROVED reconciliation.
--   PART 9  mfin.v_bank_gl_line (security_invoker, no grant to
--           authenticated — security-definer functions only).
--   PART 10 mfin.fn_mfin_bank_gl_balance — fixes G3.
--   PART 11 RLS (restrictive org + password guard; permissive SELECT gated
--           by fn_mfin_privileged_orgs) and the G4 policy-role normalization
--           on bank_statement/bank_statement_line (public -> authenticated).
--   PART 12 Register MFIN_ACC_BANK_RECON and its grants.
--   PART 13 Closing assertions.
--
-- Schema: mfin, admin. Transactional.

begin;

-- ============================================================================
-- PART 0 — Extend fn_mfin_assert_tenant_fk (additive). See the deviation
-- note above. Preflight re-checks the current body still has exactly the
-- branches we expect to carry forward, so this never silently drops one.
-- ============================================================================
do $$
begin
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'mfin' and p.proname = 'fn_mfin_assert_tenant_fk'
      and pg_get_functiondef(p.oid) like '%''legal entity''%'
      and pg_get_functiondef(p.oid) like '%''accounting period''%'
      and pg_get_functiondef(p.oid) like '%''account'' then%'
  ) then
    raise exception 'mfin.fn_mfin_assert_tenant_fk does not have the expected existing branches. Re-verify its body before applying this file — PART 0 is written to extend it, not replace its logic.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_assert_tenant_fk' and pg_get_functiondef(p.oid) like '%''bank statement line''%') then
    raise exception 'fn_mfin_assert_tenant_fk already has a bank statement line branch. Nothing was changed.';
  end if;
end $$;

create or replace function mfin.fn_mfin_assert_tenant_fk(p_organization_id bigint, p_entity text, p_id uuid)
returns void
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_owner bigint;
begin
  if p_id is null then
    raise exception '% is required.', p_entity using errcode = 'null_value_not_allowed';
  end if;

  case p_entity
    when 'legal entity'     then select organization_id into v_owner from mfin.legal_entity      where id = p_id;
    when 'customer'         then select organization_id into v_owner from mfin.customer          where id = p_id;
    when 'vendor'           then select organization_id into v_owner from mfin.vendor            where id = p_id;
    when 'accounting book'  then select organization_id into v_owner from mfin.accounting_book   where id = p_id;
    when 'payment term'     then select organization_id into v_owner from mfin.payment_term      where id = p_id;
    when 'project'          then select organization_id into v_owner from mfin.project           where id = p_id;
    -- PARENT-owned: resolved through Stage 1's own resolvers rather than a
    -- re-derived join, so there is one definition of each ownership path.
    when 'accounting period' then
      select mfin.fn_mfin_org_of_fiscal_year(ap.fiscal_year_id) into v_owner
      from mfin.accounting_period ap where ap.id = p_id;
    when 'account' then
      select mfin.fn_mfin_org_of_chart_of_accounts(a.chart_of_accounts_id) into v_owner
      from mfin.account a where a.id = p_id;
    -- Added for P7A (mfin_p7a_01). Same "resolve the one owning join" style
    -- as the two branches immediately above.
    when 'bank statement line' then
      select organization_id into v_owner from mfin.bank_statement_line where id = p_id;
    when 'journal entry line' then
      select je.organization_id into v_owner
      from mfin.journal_entry_line jel join mfin.journal_entry je on je.id = jel.journal_entry_id
      where jel.id = p_id;
    -- ⚠️ Fail closed on a kind nobody wrote a branch for. A silent pass here
    --    would be an unchecked foreign key wearing the look of a checked one.
    else raise exception 'Internal: no tenant rule defined for entity kind %.', p_entity;
  end case;

  if v_owner is null then
    raise exception 'The selected % does not exist.', p_entity using errcode = 'foreign_key_violation';
  end if;
  if v_owner <> p_organization_id then
    raise exception 'The selected % belongs to a different organization.', p_entity
      using errcode = 'insufficient_privilege';
  end if;
end $function$;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_application_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  if v_application_id is null then raise exception 'The MFIN application row is missing or inactive. Nothing was changed.'; end if;

  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'bank_statement' and column_name in ('source_file_sha256', 'import_job_id')) then
    raise exception 'mfin.bank_statement already has source_file_sha256 or import_job_id. Nothing was changed.';
  end if;
  if exists (select 1 from information_schema.tables where table_schema = 'mfin' and table_name like 'bank_reconciliation%') then
    raise exception 'A mfin.bank_reconciliation* object already exists. Nothing was changed.';
  end if;
  if exists (select 1 from information_schema.views where table_schema = 'mfin' and table_name = 'v_bank_gl_line') then
    raise exception 'mfin.v_bank_gl_line already exists. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.tables where table_schema = 'mfin' and table_name = 'import_job') then
    raise exception 'mfin.import_job not found. Re-verify before applying.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_assert_tenant_fk') then
    raise exception 'mfin.fn_mfin_assert_tenant_fk not found. Re-verify before applying.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_assert_entity_alignment') then
    raise exception 'mfin.fn_mfin_assert_entity_alignment not found. Re-verify before applying.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_privileged_orgs') then
    raise exception 'mfin.fn_mfin_privileged_orgs not found. Re-verify before applying.';
  end if;
  if exists (select 1 from admin.application_interface where application_id = v_application_id and interface_code = 'MFIN_ACC_BANK_RECON') then
    raise exception 'MFIN_ACC_BANK_RECON already exists. Nothing was changed.';
  end if;

  -- Re-confirm account 1010's flags on every application of this file (cheap, and the
  -- whole eligibility model for bank GL lines rests on this being true).
  if not exists (
    select 1 from mfin.account where account_code = '1010' and reconciliation_required = true and control_account = false
  ) then
    raise exception 'Account 1010 no longer has reconciliation_required=true/control_account=false. Re-verify before applying.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — bank_statement: source file identity + import linkage.
-- ============================================================================
alter table mfin.bank_statement
  add column source_file_sha256 text,
  add column import_job_id uuid references mfin.import_job (id);

create unique index uq_mfin_bank_statement_account_file_hash
  on mfin.bank_statement (bank_account_id, source_file_sha256)
  where source_file_sha256 is not null;

comment on column mfin.bank_statement.source_file_sha256 is
  'SHA-256 of the imported statement file, for duplicate-import detection. Null for statements entered before this column existed, or created without a source file.';
comment on column mfin.bank_statement.import_job_id is
  'The import_job this statement came from, when it was imported rather than entered directly.';

-- mfin.bank_statement_line is explicitly NOT changed in this part, per the prompt.

-- ============================================================================
-- PART 3 — mfin.bank_reconciliation.
-- ============================================================================
create table mfin.bank_reconciliation (
  id                      uuid primary key default gen_random_uuid(),
  organization_id         bigint not null references admin.organization (organization_id),
  legal_entity_id         uuid not null,
  accounting_book_id      uuid not null references mfin.accounting_book (id),
  bank_account_id         uuid not null references mfin.bank_account (id),
  statement_id            uuid not null references mfin.bank_statement (id),
  period_start            date not null,
  period_end              date not null,
  status                  text not null default 'DRAFT' check (status in ('DRAFT', 'SUBMITTED', 'APPROVED')),
  statement_opening       numeric not null,
  statement_closing       numeric not null,
  gl_closing              numeric,
  unmatched_gl_total      numeric,
  unmatched_bank_total    numeric,
  difference              numeric,
  auto_confirm_level      text not null default 'HIGH_ONLY' check (auto_confirm_level in ('NONE', 'HIGH_ONLY', 'HIGH_AND_MEDIUM')),
  prior_reconciliation_id uuid references mfin.bank_reconciliation (id),
  corrects_reconciliation_id uuid references mfin.bank_reconciliation (id),
  prepared_by             uuid not null,
  submitted_by            uuid,
  submitted_at            timestamptz,
  approved_by             uuid,
  approved_at             timestamptz,
  rejected_by             uuid,
  rejected_at             timestamptz,
  rejection_note          text,
  version                 int not null default 1,
  snapshot                jsonb,
  snapshot_sha256         text,
  notes                   text,
  created_at              timestamptz not null default now(),
  created_by              uuid not null,
  updated_at              timestamptz not null default now(),
  updated_by              uuid,
  constraint chk_mfin_bank_reconciliation_period check (period_end >= period_start),
  constraint chk_mfin_bank_reconciliation_approver_distinct check (
    status <> 'APPROVED' or (approved_by is distinct from submitted_by and approved_by is distinct from prepared_by)
  ),
  constraint chk_mfin_bank_reconciliation_approved_requires_snapshot check (
    status <> 'APPROVED' or snapshot_sha256 is not null
  ),
  constraint chk_mfin_bank_reconciliation_rejected_requires_note check (
    rejected_by is null or coalesce(btrim(rejection_note), '') <> ''
  )
);

comment on table mfin.bank_reconciliation is
  'One reconciliation attempt for one bank_statement. A correction after approval is a new row (corrects_reconciliation_id), never a change to an approved one.';

create unique index uq_mfin_bank_reconciliation_statement_active
  on mfin.bank_reconciliation (statement_id)
  where status in ('DRAFT', 'SUBMITTED', 'APPROVED');

create unique index uq_mfin_bank_reconciliation_account_period_approved
  on mfin.bank_reconciliation (bank_account_id, period_end)
  where status = 'APPROVED';

create index idx_mfin_bank_reconciliation_org on mfin.bank_reconciliation (organization_id, bank_account_id, period_end desc);

-- ============================================================================
-- PART 4 — mfin.bank_reconciliation_match.
-- ============================================================================
create table mfin.bank_reconciliation_match (
  id                uuid primary key default gen_random_uuid(),
  organization_id   bigint not null references admin.organization (organization_id),
  reconciliation_id uuid not null references mfin.bank_reconciliation (id),
  statement_line_id uuid not null references mfin.bank_statement_line (id),
  gl_line_id        uuid references mfin.journal_entry_line (id),
  source_type       text check (source_type in ('RECEIPT', 'PAYMENT', 'JOURNAL')),
  source_id         uuid,
  method            text not null check (method in ('AUTO', 'MANUAL')),
  rule_code         text not null check (rule_code in ('R1', 'R2', 'R3', 'R4', 'MANUAL')),
  confidence        text not null check (confidence in ('HIGH', 'MEDIUM', 'LOW')),
  status            text not null default 'SUGGESTED' check (status in ('SUGGESTED', 'CONFIRMED', 'EXCEPTION', 'REJECTED')),
  disposition       text check (disposition in ('TIMING', 'ADJUSTMENT_JOURNAL', 'NSF_REVERSAL', 'UNIDENTIFIED', 'DUPLICATE', 'ERROR_AT_SOURCE')),
  exception_note    text,
  assigned_to       uuid,
  confirmed_by      uuid,
  confirmed_at      timestamptz,
  statement_amount  numeric not null,
  gl_amount         numeric,
  created_at        timestamptz not null default now(),
  created_by        uuid not null,
  updated_at        timestamptz not null default now(),
  updated_by        uuid,
  constraint chk_mfin_recon_match_confirmed_requires_gl check (
    status <> 'CONFIRMED' or (gl_line_id is not null and statement_amount = gl_amount)
  ),
  constraint chk_mfin_recon_match_exception_requires_disposition check (
    status <> 'EXCEPTION' or (disposition is not null and coalesce(btrim(exception_note), '') <> '')
  ),
  constraint chk_mfin_recon_match_disposition_only_on_exception check (
    disposition is null or status = 'EXCEPTION'
  )
);

comment on table mfin.bank_reconciliation_match is
  'Proposed or confirmed pairing of one bank_statement_line to one journal_entry_line (or, for an exception, to neither — just a recorded disposition). A line is matched at most once while CONFIRMED (both uniqueness constraints below).';

create unique index uq_mfin_recon_match_statement_line_confirmed
  on mfin.bank_reconciliation_match (statement_line_id)
  where status = 'CONFIRMED';

create unique index uq_mfin_recon_match_gl_line_confirmed
  on mfin.bank_reconciliation_match (gl_line_id)
  where status = 'CONFIRMED';

create index idx_mfin_recon_match_reconciliation on mfin.bank_reconciliation_match (reconciliation_id, status);

-- ============================================================================
-- PART 5 — mfin.bank_reconciliation_adjustment.
-- ============================================================================
create table mfin.bank_reconciliation_adjustment (
  id                uuid primary key default gen_random_uuid(),
  organization_id   bigint not null references admin.organization (organization_id),
  reconciliation_id uuid not null references mfin.bank_reconciliation (id),
  statement_line_id uuid references mfin.bank_statement_line (id),
  journal_entry_id  uuid not null references mfin.journal_entry (id),
  description       text not null,
  amount            numeric not null,
  status            text not null default 'PENDING' check (status in ('PENDING', 'APPROVED')),
  raised_by         uuid not null,
  approved_by       uuid,
  approved_at       timestamptz,
  created_at        timestamptz not null default now(),
  created_by        uuid not null,
  updated_at        timestamptz not null default now(),
  updated_by        uuid,
  constraint chk_mfin_recon_adjustment_description check (coalesce(btrim(description), '') <> ''),
  constraint chk_mfin_recon_adjustment_approved_requires_approver check (
    status <> 'APPROVED' or approved_by is not null
  )
);

comment on table mfin.bank_reconciliation_adjustment is
  'A fee/charge/interest/NSF journal raised while reconciling, linked back to the reconciliation and (usually) the statement line that caused it. The journal itself is a normal posted mfin.journal_entry — this table only records the link and the approval.';

create unique index uq_mfin_recon_adjustment_journal on mfin.bank_reconciliation_adjustment (journal_entry_id);
create index idx_mfin_recon_adjustment_reconciliation on mfin.bank_reconciliation_adjustment (reconciliation_id);

-- ============================================================================
-- PART 6 — mfin.bank_reconciliation_event. Insert-only.
-- ============================================================================
create table mfin.bank_reconciliation_event (
  id                uuid primary key default gen_random_uuid(),
  organization_id   bigint not null references admin.organization (organization_id),
  reconciliation_id uuid not null references mfin.bank_reconciliation (id),
  action            text not null,
  actor             uuid not null,
  at                timestamptz not null default now(),
  payload           jsonb not null default '{}'::jsonb,
  correlation_id    uuid,
  constraint chk_mfin_recon_event_action check (coalesce(btrim(action), '') <> '')
);

comment on table mfin.bank_reconciliation_event is
  'Append-only audit trail of everything that happened to a reconciliation (started, matched, confirmed, flagged, submitted, approved, rejected). payload must never contain a raw bank description or account number — only structured, already-redacted fields.';

create index idx_mfin_recon_event_reconciliation on mfin.bank_reconciliation_event (reconciliation_id, at);

-- ============================================================================
-- PART 7 — Tenant / entity / book alignment triggers.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_recon_match_alignment()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_recon mfin.bank_reconciliation;
begin
  select * into v_recon from mfin.bank_reconciliation where id = new.reconciliation_id;
  if v_recon.id is null then
    raise exception 'Unknown reconciliation.' using errcode = 'foreign_key_violation';
  end if;
  new.organization_id := v_recon.organization_id;

  perform mfin.fn_mfin_assert_tenant_fk(v_recon.organization_id, 'bank statement line', new.statement_line_id);
  if not exists (
    select 1 from mfin.bank_statement_line bsl
    where bsl.id = new.statement_line_id and bsl.statement_id = v_recon.statement_id
  ) then
    raise exception 'That statement line does not belong to this reconciliation''s statement.' using errcode = '42501';
  end if;

  if new.gl_line_id is not null then
    perform mfin.fn_mfin_assert_tenant_fk(v_recon.organization_id, 'journal entry line', new.gl_line_id);
    if not exists (
      select 1 from mfin.journal_entry_line jel
      join mfin.journal_entry je on je.id = jel.journal_entry_id
      where jel.id = new.gl_line_id and je.organization_id = v_recon.organization_id and je.accounting_book_id = v_recon.accounting_book_id
    ) then
      raise exception 'That GL line does not belong to this reconciliation''s organization/book.' using errcode = '42501';
    end if;
  end if;

  return new;
end;
$function$;

create trigger trg_mfin_guard_recon_match_alignment
  before insert or update on mfin.bank_reconciliation_match
  for each row execute function mfin.fn_mfin_guard_recon_match_alignment();

create or replace function mfin.fn_mfin_guard_recon_adjustment_alignment()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_recon mfin.bank_reconciliation;
  v_je    mfin.journal_entry;
  v_gl    uuid;
  v_has_bank_line boolean;
begin
  select * into v_recon from mfin.bank_reconciliation where id = new.reconciliation_id;
  if v_recon.id is null then
    raise exception 'Unknown reconciliation.' using errcode = 'foreign_key_violation';
  end if;
  new.organization_id := v_recon.organization_id;

  select * into v_je from mfin.journal_entry where id = new.journal_entry_id;
  if v_je.id is null then
    raise exception 'Unknown journal entry.' using errcode = 'foreign_key_violation';
  end if;
  if v_je.status_code is distinct from 'POSTED' then
    raise exception 'The adjustment journal must be posted.' using errcode = '42501';
  end if;
  if v_je.organization_id <> v_recon.organization_id or v_je.accounting_book_id <> v_recon.accounting_book_id then
    raise exception 'The adjustment journal must be in the same organization/book as the reconciliation.' using errcode = '42501';
  end if;

  select gl_account_id into v_gl from mfin.bank_account where id = v_recon.bank_account_id;
  select exists (
    select 1 from mfin.journal_entry_line jel where jel.journal_entry_id = v_je.id and jel.account_id = v_gl
  ) into v_has_bank_line;
  if not v_has_bank_line then
    raise exception 'The adjustment journal must have at least one line on the bank account''s GL account.' using errcode = '42501';
  end if;

  if new.statement_line_id is not null then
    perform mfin.fn_mfin_assert_tenant_fk(v_recon.organization_id, 'bank statement line', new.statement_line_id);
    if not exists (
      select 1 from mfin.bank_statement_line bsl
      where bsl.id = new.statement_line_id and bsl.statement_id = v_recon.statement_id
    ) then
      raise exception 'That statement line does not belong to this reconciliation''s statement.' using errcode = '42501';
    end if;
  end if;

  return new;
end;
$function$;

create trigger trg_mfin_guard_recon_adjustment_alignment
  before insert or update on mfin.bank_reconciliation_adjustment
  for each row execute function mfin.fn_mfin_guard_recon_adjustment_alignment();

create or replace function mfin.fn_mfin_guard_recon_event_org()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint;
begin
  select organization_id into v_org from mfin.bank_reconciliation where id = new.reconciliation_id;
  if v_org is null then raise exception 'Unknown reconciliation.' using errcode = 'foreign_key_violation'; end if;
  new.organization_id := v_org;
  return new;
end;
$function$;

create trigger trg_mfin_guard_recon_event_org
  before insert on mfin.bank_reconciliation_event
  for each row execute function mfin.fn_mfin_guard_recon_event_org();

-- ============================================================================
-- PART 8 — Immutability triggers.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_bank_reconciliation_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if old.status = 'APPROVED' then
    raise exception 'An approved reconciliation cannot be changed or deleted. Correct it with a new reconciliation (corrects_reconciliation_id).' using errcode = 'integrity_constraint_violation';
  end if;
  return coalesce(new, old);
end;
$function$;

create trigger trg_mfin_guard_bank_reconciliation_immutable
  before update or delete on mfin.bank_reconciliation
  for each row execute function mfin.fn_mfin_guard_bank_reconciliation_immutable();

create or replace function mfin.fn_mfin_guard_recon_match_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if old.status = 'CONFIRMED' then
    raise exception 'A confirmed match cannot be changed or deleted. Reject it and create a new match instead.' using errcode = 'integrity_constraint_violation';
  end if;
  return coalesce(new, old);
end;
$function$;

create trigger trg_mfin_guard_recon_match_immutable
  before update or delete on mfin.bank_reconciliation_match
  for each row execute function mfin.fn_mfin_guard_recon_match_immutable();

create or replace function mfin.fn_mfin_guard_recon_adjustment_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if old.status = 'APPROVED' then
    raise exception 'An approved adjustment cannot be changed or deleted.' using errcode = 'integrity_constraint_violation';
  end if;
  return coalesce(new, old);
end;
$function$;

create trigger trg_mfin_guard_recon_adjustment_immutable
  before update or delete on mfin.bank_reconciliation_adjustment
  for each row execute function mfin.fn_mfin_guard_recon_adjustment_immutable();

create or replace function mfin.fn_mfin_guard_recon_event_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if tg_op = 'DELETE' then
    raise exception 'A reconciliation event cannot be deleted.' using errcode = 'integrity_constraint_violation';
  else
    raise exception 'A reconciliation event cannot be changed.' using errcode = 'integrity_constraint_violation';
  end if;
end;
$function$;

create trigger trg_mfin_guard_recon_event_immutable
  before update or delete on mfin.bank_reconciliation_event
  for each row execute function mfin.fn_mfin_guard_recon_event_immutable();

-- bank_statement / bank_statement_line become read-only once referenced by an APPROVED reconciliation.
create or replace function mfin.fn_mfin_guard_bank_statement_locked()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_statement_id uuid;
begin
  v_statement_id := case when tg_table_name = 'bank_statement' then old.id else old.statement_id end;
  if exists (select 1 from mfin.bank_reconciliation br where br.statement_id = v_statement_id and br.status = 'APPROVED') then
    raise exception 'This statement is locked — it has an approved reconciliation.' using errcode = 'integrity_constraint_violation';
  end if;
  return coalesce(new, old);
end;
$function$;

create trigger trg_mfin_guard_bank_statement_locked
  before update or delete on mfin.bank_statement
  for each row execute function mfin.fn_mfin_guard_bank_statement_locked();

create trigger trg_mfin_guard_bank_statement_line_locked
  before update or delete on mfin.bank_statement_line
  for each row execute function mfin.fn_mfin_guard_bank_statement_locked();

-- ============================================================================
-- PART 9 — mfin.v_bank_gl_line. security_invoker; no grant to authenticated.
-- ============================================================================
-- Filters exactly as mfin.fn_mfin_bank_book_balance does today
-- (je.status_code = 'POSTED', no line-status filter) so the two agree on
-- identical input — that agreement is PART 10's own test.
create view mfin.v_bank_gl_line
with (security_invoker = true)
as
select
  jel.id as journal_entry_line_id,
  je.id as journal_entry_id,
  je.organization_id,
  je.accounting_book_id,
  ba.id as bank_account_id,
  je.journal_number,
  je.journal_date as posting_date,
  (jel.debit_amount - jel.credit_amount) as signed_amount,
  je.source_document_type,
  je.source_document_id,
  coalesce(r.receipt_number, p.payment_number) as document_number,
  coalesce(r.reference_number, p.reference_number) as reference,
  (je.reversal_journal_entry_id is not null or exists (
     select 1 from mfin.journal_entry je2 where je2.reversal_journal_entry_id = je.id
   )) as is_reversal
from mfin.journal_entry_line jel
join mfin.journal_entry je on je.id = jel.journal_entry_id
join mfin.bank_account ba on ba.gl_account_id = jel.account_id and ba.organization_id = je.organization_id and ba.owner_type = 'ORGANIZATION'
left join mfin.receipt r on je.source_document_type = 'AR_RECEIPT' and r.id = je.source_document_id
left join mfin.payment p on je.source_document_type = 'AP_PAYMENT' and p.id = je.source_document_id
where je.status_code = 'POSTED';

comment on view mfin.v_bank_gl_line is
  'One row per posted journal_entry_line on an organization bank account''s GL account. Not granted to authenticated — read only through security-definer functions (fn_mfin_bank_gl_balance, and P7B''s matching engine).';

-- ============================================================================
-- PART 10 — fn_mfin_bank_gl_balance. Fixes G3.
-- ============================================================================
create or replace function mfin.fn_mfin_bank_gl_balance(p_bank_account_id uuid, p_book_id uuid, p_as_of date default current_date)
returns numeric
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_bal numeric;
begin
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_BANK_ACCOUNT', 'READ');

  if not exists (select 1 from mfin.bank_account where id = p_bank_account_id and organization_id = v_org and owner_type = 'ORGANIZATION') then
    raise exception 'Only a company bank account has a GL balance.';
  end if;

  select coalesce(sum(v.signed_amount), 0) into v_bal
  from mfin.v_bank_gl_line v
  where v.bank_account_id = p_bank_account_id
    and v.accounting_book_id = p_book_id
    and v.organization_id = v_org
    and v.posting_date <= p_as_of;

  return v_bal;
end;
$function$;

comment on function mfin.fn_mfin_bank_gl_balance is
  'Fixes G3. Same balance as fn_mfin_bank_book_balance (identical filters: status_code=POSTED, journal_date<=as_of), but sourced from v_bank_gl_line and scoped to one accounting book. fn_mfin_bank_book_balance is left untouched; a test asserts the two agree on the fixture once one exists.';

revoke all on function mfin.fn_mfin_bank_gl_balance(uuid, uuid, date) from public, anon;
grant execute on function mfin.fn_mfin_bank_gl_balance(uuid, uuid, date) to authenticated;

-- ============================================================================
-- PART 11 — RLS, and the G4 policy-role normalization.
-- ============================================================================
alter table mfin.bank_reconciliation enable row level security;
alter table mfin.bank_reconciliation_match enable row level security;
alter table mfin.bank_reconciliation_adjustment enable row level security;
alter table mfin.bank_reconciliation_event enable row level security;

create policy mfin_bank_reconciliation_active_organization_only on mfin.bank_reconciliation
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_bank_reconciliation_must_change_password_guard on mfin.bank_reconciliation
  as restrictive for all to authenticated using (not admin.fn_session_must_change_password());
create policy mfin_bank_reconciliation_select on mfin.bank_reconciliation
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_RECON'], 'READ')));

create policy mfin_bank_reconciliation_match_active_organization_only on mfin.bank_reconciliation_match
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_bank_reconciliation_match_must_change_password_guard on mfin.bank_reconciliation_match
  as restrictive for all to authenticated using (not admin.fn_session_must_change_password());
create policy mfin_bank_reconciliation_match_select on mfin.bank_reconciliation_match
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_RECON'], 'READ')));

create policy mfin_bank_reconciliation_adjustment_active_organization_only on mfin.bank_reconciliation_adjustment
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_bank_reconciliation_adjustment_must_change_password_guard on mfin.bank_reconciliation_adjustment
  as restrictive for all to authenticated using (not admin.fn_session_must_change_password());
create policy mfin_bank_reconciliation_adjustment_select on mfin.bank_reconciliation_adjustment
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_RECON'], 'READ')));

create policy mfin_bank_reconciliation_event_active_organization_only on mfin.bank_reconciliation_event
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_bank_reconciliation_event_must_change_password_guard on mfin.bank_reconciliation_event
  as restrictive for all to authenticated using (not admin.fn_session_must_change_password());
create policy mfin_bank_reconciliation_event_select on mfin.bank_reconciliation_event
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_RECON'], 'READ')));

revoke all on mfin.bank_reconciliation, mfin.bank_reconciliation_match, mfin.bank_reconciliation_adjustment, mfin.bank_reconciliation_event from public, anon;
grant select on mfin.bank_reconciliation, mfin.bank_reconciliation_match, mfin.bank_reconciliation_adjustment, mfin.bank_reconciliation_event to authenticated;

-- G4: bank_statement/bank_statement_line policies currently target {public} (confirmed
-- read-only: pg_policy.polroles is the all-zero/"public" marker on all three policies on
-- both tables). Every other org-scoped table in this program targets {authenticated}.
-- Normalized here by copying each policy's own USING expression VERBATIM (read straight
-- from pg_get_expr(polqual, polrelid) against the live catalog, not re-derived) and
-- changing only the role list — including mfin_bank_statement_select's real privilege
-- gate (organization_id = ANY(fn_mfin_privileged_orgs('MFIN_ACC_BANK_STATEMENT','READ'))),
-- which is NOT "using (true)". An earlier draft of this file got that wrong — it would
-- have replaced a privilege-gated SELECT with an unconditional one, widening access. That
-- was caught before this file was finalized, never applied.
drop policy if exists mfin_active_organization_only on mfin.bank_statement;
create policy mfin_active_organization_only on mfin.bank_statement
  as restrictive for all to authenticated using (organization_id is null or organization_id = admin.fn_caller_organization_id());
drop policy if exists must_change_password_guard on mfin.bank_statement;
create policy must_change_password_guard on mfin.bank_statement
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
drop policy if exists mfin_bank_statement_select on mfin.bank_statement;
create policy mfin_bank_statement_select on mfin.bank_statement
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_STATEMENT'], 'READ')));

drop policy if exists mfin_active_organization_only on mfin.bank_statement_line;
create policy mfin_active_organization_only on mfin.bank_statement_line
  as restrictive for all to authenticated using (organization_id is null or organization_id = admin.fn_caller_organization_id());
drop policy if exists must_change_password_guard on mfin.bank_statement_line;
create policy must_change_password_guard on mfin.bank_statement_line
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
drop policy if exists mfin_bank_statement_line_select on mfin.bank_statement_line;
create policy mfin_bank_statement_line_select on mfin.bank_statement_line
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_STATEMENT'], 'READ')));

-- ============================================================================
-- PART 12 — Register MFIN_ACC_BANK_RECON (see the deviation note above).
-- ============================================================================
do $$
declare v_application_id bigint; v_module_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  select module_id into v_module_id from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ACCOUNTING' and status = true;
  if v_module_id is null then raise exception 'MFIN has no active MFIN_ACCOUNTING module. Nothing was changed.'; end if;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name,
     interface_description, interface_type, route, component_key, is_navigable, display_order, status)
  values
    (v_application_id, v_module_id, null, 'MFIN_ACC_BANK_RECON', 'Bank Reconciliation',
     'Matches bank statement lines to posted GL activity, records exceptions and adjustments, and produces an approved reconciliation certificate for each period.',
     'PAGE', '/mfin/accounting/bank-reconciliation', 'mfin.accounting.bank-reconciliation', true, 50, true);
end $$;

insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'MFIN_ACC_BANK_RECON'
join admin.privilege p on (
     (r.role_code in ('MFIN_ADMIN', 'FINAD') and p.privilege_code = 'FULL_ACCESS')
  or (r.role_code in ('OWNER', 'ACCOUNTANT') and p.privilege_code in ('READ', 'CREATE', 'UPDATE', 'DOWNLOAD'))
  or (r.role_code = 'CONTROLLER' and p.privilege_code in ('READ', 'APPROVE', 'DOWNLOAD'))
  or (r.role_code = 'AUDITOR' and p.privilege_code in ('READ', 'DOWNLOAD'))
)
where r.role_code in ('MFIN_ADMIN', 'FINAD', 'OWNER', 'ACCOUNTANT', 'CONTROLLER', 'AUDITOR');

-- ============================================================================
-- PART 13 — Closing assertions.
-- ============================================================================
do $$
declare v_count int; v_grant_count int; v_cols int;
begin
  select count(*) into v_cols from information_schema.columns
  where table_schema = 'mfin' and table_name = 'bank_statement' and column_name in ('source_file_sha256', 'import_job_id');
  if v_cols <> 2 then raise exception 'bank_statement did not gain both new columns.'; end if;

  select count(*) into v_count from information_schema.tables
  where table_schema = 'mfin' and table_name in ('bank_reconciliation', 'bank_reconciliation_match', 'bank_reconciliation_adjustment', 'bank_reconciliation_event');
  if v_count <> 4 then raise exception 'Expected 4 new bank_reconciliation* tables, found %.', v_count; end if;

  if not exists (select 1 from information_schema.views where table_schema = 'mfin' and table_name = 'v_bank_gl_line') then
    raise exception 'mfin.v_bank_gl_line was not created.';
  end if;

  select count(*) into v_count from admin.application_interface where interface_code = 'MFIN_ACC_BANK_RECON' and status = true;
  if v_count <> 1 then raise exception 'Expected exactly one active MFIN_ACC_BANK_RECON interface, found %.', v_count; end if;

  select count(*) into v_grant_count from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id
  where ai.interface_code = 'MFIN_ACC_BANK_RECON';

  raise notice 'P7A applied. 4 tables + 1 view + fn_mfin_bank_gl_balance created. MFIN_ACC_BANK_RECON registered with % grant row(s). bank_statement/bank_statement_line policies normalized to authenticated (G4). No synthetic org exists yet, so no reconciliation test could be run against real data in this pass.', v_grant_count;
end $$;

notify pgrst, 'reload schema';

commit;


-- ############################################################################
-- SECTION C8 — mfin_p7a_02_test_fixture_amazon001_PROPOSED.sql
-- ############################################################################

-- Druthion One / MFin Build Playbook P7A — test fixture data for AMAZON 001 (org 180).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p7a_02_test_fixture_amazon001_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- P7A's own test list ("apply/rollback/reapply; each unique index rejects a
-- duplicate; ...; view totals agree with the old balance function; existing
-- bank import tests pass") cannot be run against production with zero bank
-- data anywhere. Confirmed read-only, at the owner's direction (use an
-- existing organization rather than inventing a synthetic one):
--   - ZOHO-T01 (org 223): has user roles, but NO MFin setup at all — no
--     accounting book, no legal entity, no chart of accounts.
--   - AMAZON 001 (org 180): has one book (PRIMARY), one legal entity, one
--     active chart of accounts, and account 1010 "Operating Bank Account"
--     with reconciliation_required=true / control_account=false — but zero
--     bank_account, bank_statement, bank_statement_line, or posted journal
--     rows. Every one of the 5 organizations with any MFin book at all is
--     in the same state — none has bank-side data to reconcile against.
-- AMAZON 001 is the one the owner pointed at that already has a usable
-- book/entity/chart, so this file adds the missing bank-side layer to it —
-- nothing else about org 180 is touched.
--
-- This is clearly-labeled TEST FIXTURE data, not a real bank account: no
-- real institution, no real account number (account_number_enc below is a
-- placeholder byte string, not run through the app's real encryption
-- pipeline — it will not decrypt to anything meaningful, which is correct
-- for fixture data and is flagged so nobody mistakes it for a usable
-- encrypted value), no real money movement. Journal dates are in Feb 2026
-- (an already-open period), not today, so this reads unambiguously as
-- historical test data rather than something that just happened.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
-- ⚠️ UNLIKE EVERY OTHER FILE IN THIS PROGRAM SO FAR, THIS ONE WRITES DATA,
--    not just schema. It adds one bank_account, one bank_statement, four
--    bank_statement_line rows, and two POSTED journal entries to the real
--    AMAZON 001 (org 180) organization. Read it in full before applying.
--
-- ============================================================================
-- A CONSEQUENCE OF P2's OWN WORK, FLAGGED SO THE ROLLBACK ISN'T A SURPRISE
-- ============================================================================
-- mfin_p2_04 (already live) made posted journal_entry/journal_entry_line
-- rows immutable — UPDATE/DELETE raise, with one narrow exception for
-- fn_mfin_reverse_journal's reversal-linking. That protection does not
-- get a fixture-data exception: the two journals this file posts are
-- posted the same way any real journal is, through fn_mfin_write_journal,
-- and are just as immutable afterward. The rollback file removes the
-- bank_account/bank_statement/bank_statement_line rows (none of those are
-- immutable yet — no APPROVED reconciliation can exist to lock them) but
-- CANNOT delete the two journal entries. If they ever need to come out of
-- org 180's books, that is a reversal (fn_mfin_reverse_journal), the same
-- correction path every real journal uses — never a delete.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — re-confirms org 180's shape and that none of this
--           fixture already exists.
--   PART 2  mfin.bank_account — one ORGANIZATION-owned account on GL 1010.
--   PART 3  mfin.bank_statement — Feb 2026, opening 50,000.00 / closing
--           65,500.00 (consistent with the four lines below).
--   PART 4  mfin.bank_statement_line — four lines: two with an obvious GL
--           counterpart (posted in Part 5), two deliberately left
--           unmatched (a bank charge and an unidentified deposit) so
--           P7B's exception path has something real to find.
--   PART 5  Two posted journal entries via fn_mfin_write_journal (module
--           GL, source type TEST_FIXTURE, prefix TST) — the GL side of
--           lines 1 and 2.
--   PART 6  Closing assertions.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare
  v_org bigint := 180;
  v_book uuid := '6cc7b510-bfda-4f98-a08b-7ad9a7ed4683';
  v_entity uuid := '2a73015d-b293-4962-abba-4204b67b9cb8';
  v_acct_1010 uuid := 'e7879073-9e10-49a5-8978-2ba64d94f89c';
  v_acct_1100 uuid := '5f225aca-7e04-4309-9bcc-0a176885ecdb';
  v_acct_2000 uuid := '5b765939-4da6-4e56-a967-ad139b1b95d9';
begin
  if not exists (select 1 from admin.organization where organization_id = v_org and organization_code = 'AMAZON 001' and status = true) then
    raise exception 'Organization 180 is not AMAZON 001 / is not active. Re-verify before applying.';
  end if;
  if not exists (select 1 from mfin.accounting_book where id = v_book and organization_id = v_org and book_type = 'PRIMARY') then
    raise exception 'The expected PRIMARY book for org 180 was not found at the expected id. Re-verify before applying.';
  end if;
  if not exists (select 1 from mfin.legal_entity where id = v_entity and organization_id = v_org) then
    raise exception 'The expected legal entity for org 180 was not found. Re-verify before applying.';
  end if;
  if not exists (select 1 from mfin.account where id = v_acct_1010 and account_code = '1010' and reconciliation_required = true and control_account = false) then
    raise exception 'Account 1010 no longer matches what this fixture expects. Re-verify before applying.';
  end if;
  if not exists (select 1 from mfin.account where id = v_acct_1100 and account_code = '1100') then
    raise exception 'Account 1100 (Accounts Receivable) not found at the expected id.';
  end if;
  if not exists (select 1 from mfin.account where id = v_acct_2000 and account_code = '2000') then
    raise exception 'Account 2000 (Accounts Payable) not found at the expected id.';
  end if;
  if exists (select 1 from mfin.bank_account where organization_id = v_org) then
    raise exception 'org 180 already has a bank_account. This fixture was already applied, or something else got there first. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.journal_entry where organization_id = v_org and source_document_type = 'TEST_FIXTURE') then
    raise exception 'org 180 already has TEST_FIXTURE journal entries. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_write_journal') then
    raise exception 'mfin.fn_mfin_write_journal not found. Re-verify before applying.';
  end if;
  if not exists (
    select 1 from mfin.accounting_period ap
    join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
    join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
    where fc.legal_entity_id = v_entity and ap.status_code = 'OPEN' and '2026-02-15'::date between ap.start_date and ap.end_date
  ) then
    raise exception 'Feb 2026 is not an OPEN period for org 180''s legal entity. Re-verify before applying — the fixture dates assume it is.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — mfin.bank_account.
-- ============================================================================
insert into mfin.bank_account (
  id, organization_id, legal_entity_id, owner_type, account_code, account_holder_name, bank_name,
  account_number_enc, account_number_last4, number_fingerprint, account_type, currency_code,
  gl_account_id, opened_date, status, is_default, created_by, updated_by
)
select
  '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001'::uuid, 180, '2a73015d-b293-4962-abba-4204b67b9cb8'::uuid, 'ORGANIZATION',
  'BANK-1010-TEST', 'AMAZON 001 (Test Fixture — not a real account)', 'TEST FIXTURE BANK (not a real institution)',
  convert_to('TEST-FIXTURE-NO-REAL-ACCOUNT-NUMBER', 'UTF8'), '0000', 'TEST-FIXTURE-1010-AMZ001', 'CHECKING', 'INR',
  'e7879073-9e10-49a5-8978-2ba64d94f89c'::uuid, '2026-01-01'::date, 'ACTIVE', true,
  ur.auth_user_id, ur.auth_user_id
from admin.user_role ur where ur.organization_id = 180 and ur.status = true order by ur.auth_user_id limit 1;

comment on column mfin.bank_account.account_number_enc is
  'For bank_account id 0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001 (the P7A test fixture on org 180): this is a plain placeholder byte string, NOT run through the real encryption pipeline. It will not decrypt to anything. Every other row''s value is real encrypted data.';

-- ============================================================================
-- PART 3 — mfin.bank_statement.
-- ============================================================================
insert into mfin.bank_statement (
  id, organization_id, legal_entity_id, bank_account_id, period_from, period_to,
  opening_balance, closing_balance, source_file_name, line_count, status,
  imported_by, imported_at, created_by, updated_by
)
select
  '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002'::uuid, 180, '2a73015d-b293-4962-abba-4204b67b9cb8'::uuid,
  '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001'::uuid, '2026-02-01'::date, '2026-02-28'::date,
  50000.00, 65500.00, 'TEST FIXTURE — no real source file', 4, 'IMPORTED',
  ur.auth_user_id, now(), ur.auth_user_id, ur.auth_user_id
from admin.user_role ur where ur.organization_id = 180 and ur.status = true order by ur.auth_user_id limit 1;

-- ============================================================================
-- PART 4 — mfin.bank_statement_line. Opening 50,000.00 + (25,000 - 12,000 - 500 + 3,000) = 65,500.00.
-- ============================================================================
insert into mfin.bank_statement_line (
  id, organization_id, statement_id, bank_account_id, line_number, posting_date, description, reference,
  amount, direction, running_balance, status, created_by, updated_by
)
select v, 180, '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002'::uuid, '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001'::uuid,
       n, d, desc_, ref_, amt, dir, bal, 'UNMATCHED', actor, actor
from (
  select
    '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0011'::uuid as v, 1 as n, '2026-02-03'::date as d,
    'TEST FIXTURE — simulated customer receipt' as desc_, 'TESTREF-0001' as ref_,
    25000.00 as amt, 'IN' as dir, 75000.00 as bal
  union all
  select '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0012'::uuid, 2, '2026-02-10'::date,
    'TEST FIXTURE — simulated vendor payment', 'TESTREF-0002',
    -12000.00, 'OUT', 63000.00
  union all
  select '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0013'::uuid, 3, '2026-02-18'::date,
    'TEST FIXTURE — simulated bank charge (deliberately left unmatched, for exception testing)', 'TESTREF-0003',
    -500.00, 'OUT', 62500.00
  union all
  select '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0014'::uuid, 4, '2026-02-25'::date,
    'TEST FIXTURE — simulated unidentified deposit (deliberately left unmatched, for exception testing)', 'TESTREF-0004',
    3000.00, 'IN', 65500.00
) lines
cross join (select ur.auth_user_id as actor from admin.user_role ur where ur.organization_id = 180 and ur.status = true order by ur.auth_user_id limit 1) a;

-- ============================================================================
-- PART 5 — the GL side of lines 1 and 2, posted exactly as the app would.
-- ============================================================================
do $$
declare
  v_org bigint := 180;
  v_book uuid := '6cc7b510-bfda-4f98-a08b-7ad9a7ed4683';
  v_actor uuid;
  v_number text;
  v_je uuid;
begin
  select ur.auth_user_id into v_actor from admin.user_role ur where ur.organization_id = v_org and ur.status = true order by ur.auth_user_id limit 1;

  -- Line 1's GL side: debit bank (1010), credit Accounts Receivable (1100) — simulating
  -- a receipt hitting the bank account directly, without a real mfin.receipt row (this
  -- is a GL-level fixture for matching, not an AR workflow test).
  v_number := mfin.fn_mfin_next_journal_number(v_org, 'TST', '2026-02-03'::date);
  v_je := mfin.fn_mfin_write_journal(
    v_org, v_book, '2026-02-03'::date, v_number, 'GL', 'TEST_FIXTURE',
    'TEST FIXTURE — P7A reconciliation fixture, GL side of statement line 1',
    jsonb_build_array(
      jsonb_build_object('a', 'e7879073-9e10-49a5-8978-2ba64d94f89c', 'd', 'TEST FIXTURE receipt', 'dr', 25000.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
      jsonb_build_object('a', '5f225aca-7e04-4309-9bcc-0a176885ecdb', 'd', 'TEST FIXTURE receipt', 'dr', 0, 'cr', 25000.00, 'c', null, 'v', null, 'p', null)
    ),
    v_actor, false
  );

  -- Line 2's GL side: credit bank (1010), debit Accounts Payable (2000).
  v_number := mfin.fn_mfin_next_journal_number(v_org, 'TST', '2026-02-10'::date);
  v_je := mfin.fn_mfin_write_journal(
    v_org, v_book, '2026-02-10'::date, v_number, 'GL', 'TEST_FIXTURE',
    'TEST FIXTURE — P7A reconciliation fixture, GL side of statement line 2',
    jsonb_build_array(
      jsonb_build_object('a', '5b765939-4da6-4e56-a967-ad139b1b95d9', 'd', 'TEST FIXTURE payment', 'dr', 12000.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
      jsonb_build_object('a', 'e7879073-9e10-49a5-8978-2ba64d94f89c', 'd', 'TEST FIXTURE payment', 'dr', 0, 'cr', 12000.00, 'c', null, 'v', null, 'p', null)
    ),
    v_actor, false
  );
end $$;

-- ============================================================================
-- PART 6 — Closing assertions.
-- ============================================================================
-- NOTE: this deliberately does NOT call mfin.fn_mfin_bank_book_balance or
-- fn_mfin_bank_gl_balance here — both go through fn_mfin_write_org, which
-- requires auth.uid() to be set and raises "Not authenticated" otherwise.
-- Run from the Supabase SQL Editor (no JWT, no auth.uid()), either call
-- would fail this whole transaction for a reason that has nothing to do
-- with whether the fixture is correct. The balance is computed directly
-- here, the same arithmetic those functions do, with no privilege check —
-- appropriate for an administrative seed script, not for the functions
-- themselves. Once applied, you (or the app, once authenticated) can call
-- both functions directly to see them agree: 13000.00 either way.
do $$
declare v_bal numeric; v_lines int; v_journals int;
begin
  select count(*) into v_lines from mfin.bank_statement_line where statement_id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002'::uuid;
  if v_lines <> 4 then raise exception 'Expected 4 statement lines, found %.', v_lines; end if;

  select count(*) into v_journals from mfin.journal_entry where organization_id = 180 and source_document_type = 'TEST_FIXTURE' and status_code = 'POSTED';
  if v_journals <> 2 then raise exception 'Expected 2 posted TEST_FIXTURE journals, found %.', v_journals; end if;

  select coalesce(sum(l.debit_amount - l.credit_amount), 0) into v_bal
  from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
  where l.account_id = 'e7879073-9e10-49a5-8978-2ba64d94f89c'::uuid and je.organization_id = 180 and je.status_code = 'POSTED' and je.journal_date <= '2026-02-28'::date;

  raise notice 'Fixture applied. bank_account 0fcb7a1a...0001, bank_statement 0fcb7a1a...0002 (4 lines, 2 posted/matched-by-construction, 2 deliberately unmatched). GL 1010 balance as of 2026-02-28 = % (expected 13000.00 = 25000 debit - 12000 credit). Once you have an authenticated session, mfin.fn_mfin_bank_book_balance(''0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001'',''2026-02-28'') and mfin.fn_mfin_bank_gl_balance(same args + the book id) should both return this same number — that agreement is P7A''s own test.', v_bal;
  if v_bal <> 13000.00 then
    raise exception 'GL 1010''s balance came out to % instead of the expected 13000.00 — the two posted journals did not land as intended.', v_bal;
  end if;
end $$;

commit;
