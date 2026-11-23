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
