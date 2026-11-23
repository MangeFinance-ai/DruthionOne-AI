-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260930239000  —  MFIN: master-data and document integrity (issues #35–#46)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHY. The MFIN stories MFIN-03 … MFIN-14 (GitHub #35–#46) ask for rules the
-- screens cannot enforce on their own: no duplicate codes, names stored in one
-- canonical form, due dates the server decides, lines that can only hit eligible
-- accounts, a retried click that never books twice. Checked read-only on live
-- (2026-09-28): none of the master-data codes is unique, service_item and
-- legal_entity_currency have no client policy (repo 20260923100000 declared them,
-- live never got them), the invoice RPCs store whatever due date the browser
-- sends, and no RPC can recognise a retried request. The stories say "no
-- migration in this story"; each also says missing DB work is its own follow-up.
-- This is that follow-up, in one reviewed file.
--
-- WHAT (every part is additive; no existing row is rewritten except where noted)
--   1. helpers        fn_mfin_norm_text (trim + collapse whitespace),
--                     fn_mfin_import_context (the Import screen's documented exemptions)
--   2. uniqueness     normalized codes: account (per chart), customer / vendor / project /
--                     payment term (per organization), service item (per chart),
--                     legal-entity currency pair, receipt / payment / journal numbers,
--                     vendor bill reference (per vendor, case- and space-insensitive)
--   3. master data    BEFORE triggers: names trimmed + collapsed, codes trimmed, blank
--                     names refused, account parent in the same chart and never a
--                     cycle; CHECKs: project end >= start, money >= 0, due days >= 0
--   4. service items & legal-entity currencies: policies (routed like 235000), grants,
--                     functional-currency guard
--   5. documents      BEFORE INSERT triggers on invoices / bills / lines / receipts /
--                     payments: term, party and account must be ACTIVE; lines only on
--                     postable, non-control accounts of the right kind in the document's
--                     own legal entity; quantities and amounts finite and not negative;
--                     the DUE DATE IS CALCULATED HERE (invoice date + term due days) —
--                     the client value is a preview only; payment method from the
--                     organization's PAYMENT_METHOD code list; bank/cash account an
--                     active, postable, non-control ASSET
--   6. journal lines  finite, non-negative debit / credit
--   7. idempotency    mfin.document_request + the five create RPCs accept an optional
--                     `requestId` (uuid): the same caller, organization and key returns
--                     the first result instead of booking twice
--   8. allocate_many  locks invoices in id order (the contract comment in 20260916100000
--                     requires it; two overlapping batches could deadlock)
--   9. navigation     MFIN_ADM_SERVICE_ITEM "Products & Services" (Delivery Setup),
--                     grants mirrored from MFIN_ADM_COA; W9_STATUS code list
--
-- IMPORT CONTEXT. The Import screen's open-item conversion books opening balances
-- against 3900 Opening Balance Equity and keeps the file's own due dates. It runs
-- with `mfin.import_context = on` (set by the fn_mfin_import_run wrapper, part 1), which relaxes
-- exactly two rules: the line account KIND and the due-date recalculation. Every
-- other rule (active, postable, non-control, same legal entity) still applies.
--
-- APPLY:    after 20260930238000, as postgres. The preflight refuses — and changes
--           nothing — if any duplicate the new unique indexes would reject exists;
--           it prints which.
-- ROLLBACK: supabase/rollbacks/20260930239000_mfin_master_data_integrity_rollback.sql
-- VERIFY:   supabase/probes/mfin_master_data_integrity_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

do $pre$
declare v_dups text := '';
  procedure_missing text;
begin
  if current_user <> 'postgres' then raise exception 'PREFLIGHT P0 FAILED: apply as postgres, not %.', current_user; end if;
  select string_agg(s, ', ') into procedure_missing from unnest(array[
    'mfin.fn_mfin_privileged_orgs(text[],text)', 'mfin.fn_mfin_org_of_chart_of_accounts(uuid)',
    'mfin.fn_mfin_is_active_app_user()', 'mfin.fn_mfin_create_ar_invoice(jsonb,jsonb)',
    'mfin.fn_mfin_create_ap_invoice(jsonb,jsonb)', 'mfin.fn_mfin_create_receipt(jsonb)',
    'mfin.fn_mfin_create_payment(jsonb)', 'mfin.fn_mfin_create_manual_journal(jsonb,jsonb)',
    'mfin.fn_mfin_allocate_receipt_many(jsonb)', 'mfin.fn_mfin_allocate_payment_many(jsonb)',
    'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'admin.fn_caller_organization_id()']) s
  where to_regprocedure(s) is null;
  if procedure_missing is not null then
    raise exception 'PREFLIGHT P1 FAILED: missing %. Apply 20260930230000–238000 first.', procedure_missing;
  end if;
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)') is not null then
    raise exception 'PREFLIGHT P2 FAILED: 20260930239000 is already applied (fn_mfin_create_ar_invoice_core exists).';
  end if;

  -- P3: nothing the new unique indexes would refuse.
  select v_dups || coalesce(string_agg(format('account %s in chart %s (x%s)', k, c, n), '; '), '') into v_dups
    from (select chart_of_accounts_id c, upper(btrim(account_code)) k, count(*) n from mfin.account group by 1, 2 having count(*) > 1) d;
  select v_dups || coalesce(' ' || string_agg(format('customer %s in org %s (x%s)', k, o, n), '; '), '') into v_dups
    from (select organization_id o, upper(btrim(customer_code)) k, count(*) n from mfin.customer group by 1, 2 having count(*) > 1) d;
  select v_dups || coalesce(' ' || string_agg(format('vendor %s in org %s (x%s)', k, o, n), '; '), '') into v_dups
    from (select organization_id o, upper(btrim(vendor_code)) k, count(*) n from mfin.vendor group by 1, 2 having count(*) > 1) d;
  select v_dups || coalesce(' ' || string_agg(format('project %s in org %s (x%s)', k, o, n), '; '), '') into v_dups
    from (select organization_id o, upper(btrim(project_code)) k, count(*) n from mfin.project group by 1, 2 having count(*) > 1) d;
  select v_dups || coalesce(' ' || string_agg(format('payment term %s in org %s (x%s)', k, o, n), '; '), '') into v_dups
    from (select organization_id o, upper(btrim(term_code)) k, count(*) n from mfin.payment_term group by 1, 2 having count(*) > 1) d;
  select v_dups || coalesce(' ' || string_agg(format('service item %s in chart %s (x%s)', k, c, n), '; '), '') into v_dups
    from (select chart_of_accounts_id c, upper(btrim(item_code)) k, count(*) n from mfin.service_item group by 1, 2 having count(*) > 1) d;
  select v_dups || coalesce(' ' || string_agg(format('currency %s on legal entity %s (x%s)', k, c, n), '; '), '') into v_dups
    from (select legal_entity_id c, currency_code k, count(*) n from mfin.legal_entity_currency group by 1, 2 having count(*) > 1) d;
  select v_dups || coalesce(' ' || string_agg(format('receipt %s (x%s)', k, n), '; '), '') into v_dups
    from (select legal_entity_id, receipt_number k, count(*) n from mfin.receipt group by 1, 2 having count(*) > 1) d;
  select v_dups || coalesce(' ' || string_agg(format('payment %s (x%s)', k, n), '; '), '') into v_dups
    from (select legal_entity_id, payment_number k, count(*) n from mfin.payment group by 1, 2 having count(*) > 1) d;
  select v_dups || coalesce(' ' || string_agg(format('journal %s (x%s)', k, n), '; '), '') into v_dups
    from (select accounting_book_id, journal_number k, count(*) n from mfin.journal_entry group by 1, 2 having count(*) > 1) d;
  select v_dups || coalesce(' ' || string_agg(format('vendor bill reference %s (x%s)', k, n), '; '), '') into v_dups
    from (select legal_entity_id, vendor_id, upper(btrim(vendor_invoice_number)) k, count(*) n from mfin.ap_invoice group by 1, 2, 3 having count(*) > 1) d;
  if btrim(v_dups) <> '' then
    raise exception 'PREFLIGHT P3 FAILED: duplicates exist — resolve them first. Nothing was changed. %', btrim(v_dups);
  end if;

  -- P4: the new CHECKs hold for existing rows.
  if exists (select 1 from mfin.project where (start_date is not null and end_date is not null and end_date < start_date)
             or budget_amount < 0 or customer_bill_rate < 0) then
    raise exception 'PREFLIGHT P4 FAILED: a project has end < start or a negative budget / bill rate. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.payment_term where due_days < 0 or discount_days < 0 or discount_percent < 0 or discount_percent > 100) then
    raise exception 'PREFLIGHT P4 FAILED: a payment term has negative days or a discount outside 0–100. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.journal_entry_line where debit_amount < 0 or credit_amount < 0
             or debit_amount = 'NaN'::numeric or credit_amount = 'NaN'::numeric) then
    raise exception 'PREFLIGHT P4 FAILED: a journal line has a negative or NaN amount. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.legal_entity_currency x join mfin.legal_entity le on le.id = x.legal_entity_id
             where x.is_functional and x.currency_code <> le.functional_currency_code) then
    raise exception 'PREFLIGHT P4 FAILED: a legal entity has a functional currency row that disagrees with legal_entity.functional_currency_code. Nothing was changed.';
  end if;
  if exists (select legal_entity_id from mfin.legal_entity_currency where is_functional group by 1 having count(*) > 1) then
    raise exception 'PREFLIGHT P4 FAILED: a legal entity has two functional currency rows. Nothing was changed.';
  end if;
  raise notice 'PREFLIGHT PASSED.';
end $pre$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — helpers
-- ═══════════════════════════════════════════════════════════════════════════════

-- Human text in one canonical form: trimmed, runs of whitespace collapsed to one
-- space, empty → NULL. Codes are NOT passed through this (spaces inside a code may
-- be meaningful); they are trimmed only.
create or replace function mfin.fn_mfin_norm_text(p text)
returns text
language sql
immutable
set search_path = pg_catalog, pg_temp
as $$ select nullif(regexp_replace(btrim(p), '\s+', ' ', 'g'), '') $$;

-- TRUE only inside the Import screen's run (see the header, IMPORT CONTEXT).
create or replace function mfin.fn_mfin_import_context()
returns boolean
language sql
stable
set search_path = pg_catalog, pg_temp
as $$ select coalesce(current_setting('mfin.import_context', true), '') = 'on' $$;

-- ⚠️ NOT `alter function … set mfin.import_context = 'on'`. On Supabase `postgres`
--    is not a superuser, and PostgreSQL 15+ refuses to attach an unregistered
--    custom parameter to a function for a non-superuser ("permission denied to
--    set parameter", 42501 — the first live apply failed exactly there and
--    rolled back). A runtime set_config() of the same placeholder IS allowed, so
--    the public name becomes a thin wrapper that switches the context on for the
--    duration of the import and back off afterwards; the unchanged body lives on
--    as fn_mfin_import_run_core (the same pattern as the create RPCs, part 7).
--    A failure inside the core aborts the (sub)transaction, which reverts the
--    transaction-local setting with it.
alter function mfin.fn_mfin_import_run(text, text, jsonb, boolean) rename to fn_mfin_import_run_core;
revoke all on function mfin.fn_mfin_import_run_core(text, text, jsonb, boolean) from public, anon, authenticated;

create function mfin.fn_mfin_import_run(p_entity text, p_file_name text, p_rows jsonb, p_dry_run boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_prev text := coalesce(current_setting('mfin.import_context', true), '');
  v_result jsonb;
begin
  perform set_config('mfin.import_context', 'on', true);
  v_result := mfin.fn_mfin_import_run_core(p_entity, p_file_name, p_rows, p_dry_run);
  perform set_config('mfin.import_context', v_prev, true);
  return v_result;
end $$;
comment on function mfin.fn_mfin_import_run(text, text, jsonb, boolean) is
  'Import screen entry point: runs fn_mfin_import_run_core with mfin.import_context = on (20260930239000).';
revoke all on function mfin.fn_mfin_import_run(text, text, jsonb, boolean) from public, anon;
grant execute on function mfin.fn_mfin_import_run(text, text, jsonb, boolean) to authenticated, service_role;

revoke all on function mfin.fn_mfin_norm_text(text) from public, anon;
revoke all on function mfin.fn_mfin_import_context() from public, anon;
grant execute on function mfin.fn_mfin_norm_text(text) to authenticated;

-- The organization of a legal entity (policy anchor for legal_entity_currency).
create or replace function mfin.fn_mfin_org_of_legal_entity(p_legal_entity_id uuid)
returns bigint
language sql
stable
security definer
set search_path = mfin, pg_temp
as $$ select organization_id from mfin.legal_entity where id = p_legal_entity_id $$;
revoke all on function mfin.fn_mfin_org_of_legal_entity(uuid) from public, anon;
grant execute on function mfin.fn_mfin_org_of_legal_entity(uuid) to authenticated;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — uniqueness
-- ═══════════════════════════════════════════════════════════════════════════════
create unique index if not exists account_chart_code_norm_uq on mfin.account (chart_of_accounts_id, upper(btrim(account_code)));
create unique index if not exists customer_org_code_norm_uq on mfin.customer (organization_id, upper(btrim(customer_code)));
create unique index if not exists vendor_org_code_norm_uq on mfin.vendor (organization_id, upper(btrim(vendor_code)));
create unique index if not exists project_org_code_norm_uq on mfin.project (organization_id, upper(btrim(project_code)));
create unique index if not exists payment_term_org_code_norm_uq on mfin.payment_term (organization_id, upper(btrim(term_code)));
create unique index if not exists service_item_chart_code_norm_uq on mfin.service_item (chart_of_accounts_id, upper(btrim(item_code)));
create unique index if not exists legal_entity_currency_pair_uq on mfin.legal_entity_currency (legal_entity_id, currency_code);
create unique index if not exists legal_entity_currency_one_functional_uq on mfin.legal_entity_currency (legal_entity_id) where is_functional;
create unique index if not exists receipt_entity_number_norm_uq on mfin.receipt (legal_entity_id, receipt_number);
create unique index if not exists payment_entity_number_norm_uq on mfin.payment (legal_entity_id, payment_number);
create unique index if not exists journal_entry_book_number_uq on mfin.journal_entry (accounting_book_id, journal_number);
create unique index if not exists ap_invoice_vendor_ref_norm_uq on mfin.ap_invoice (legal_entity_id, vendor_id, upper(btrim(vendor_invoice_number)));

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — master data: canonical text, hierarchy, checks
-- ═══════════════════════════════════════════════════════════════════════════════
alter table mfin.project
  add constraint project_dates_chk check (start_date is null or end_date is null or end_date >= start_date) not valid,
  add constraint project_money_chk check (coalesce(budget_amount, 0) >= 0 and coalesce(customer_bill_rate, 0) >= 0) not valid;
alter table mfin.project validate constraint project_dates_chk;
alter table mfin.project validate constraint project_money_chk;
alter table mfin.payment_term
  add constraint payment_term_days_chk check (due_days >= 0 and coalesce(discount_days, 0) >= 0
    and coalesce(discount_percent, 0) between 0 and 100) not valid;
alter table mfin.payment_term validate constraint payment_term_days_chk;

-- One trigger function for the party / project / term / item tables. Codes are
-- trimmed when they are written or changed (never on an unrelated update, so a
-- legacy code is not "changed" behind the account guard's back); names always.
create or replace function mfin.fn_mfin_normalize_master_data()
returns trigger
language plpgsql
set search_path = mfin, pg_temp
as $$
declare v_label text;
begin
  case tg_table_name
  when 'customer' then
    if tg_op = 'INSERT' or new.customer_code is distinct from old.customer_code then new.customer_code := btrim(new.customer_code); end if;
    new.customer_name := mfin.fn_mfin_norm_text(new.customer_name);
    new.legal_name := mfin.fn_mfin_norm_text(new.legal_name);
    new.primary_contact_name := mfin.fn_mfin_norm_text(new.primary_contact_name);
    new.address_line_1 := mfin.fn_mfin_norm_text(new.address_line_1);
    new.address_line_2 := mfin.fn_mfin_norm_text(new.address_line_2);
    new.bank_name := mfin.fn_mfin_norm_text(new.bank_name);
    new.tax_identifier := nullif(btrim(new.tax_identifier), '');
    new.billing_email := nullif(btrim(new.billing_email), '');
    new.primary_contact_email := nullif(btrim(new.primary_contact_email), '');
    if new.customer_name is null then raise exception 'The customer name is required.' using errcode = 'check_violation'; end if;
    if coalesce(new.customer_code, '') = '' then raise exception 'The customer code is required.' using errcode = 'check_violation'; end if;
  when 'vendor' then
    if tg_op = 'INSERT' or new.vendor_code is distinct from old.vendor_code then new.vendor_code := btrim(new.vendor_code); end if;
    new.vendor_name := mfin.fn_mfin_norm_text(new.vendor_name);
    new.legal_name := mfin.fn_mfin_norm_text(new.legal_name);
    new.primary_contact_name := mfin.fn_mfin_norm_text(new.primary_contact_name);
    new.address_line_1 := mfin.fn_mfin_norm_text(new.address_line_1);
    new.address_line_2 := mfin.fn_mfin_norm_text(new.address_line_2);
    new.bank_name := mfin.fn_mfin_norm_text(new.bank_name);
    new.tax_identifier := nullif(btrim(new.tax_identifier), '');
    new.vendor_email := nullif(btrim(new.vendor_email), '');
    new.primary_contact_email := nullif(btrim(new.primary_contact_email), '');
    new.w9_status := upper(btrim(new.w9_status));
    if new.vendor_name is null then raise exception 'The vendor name is required.' using errcode = 'check_violation'; end if;
    if coalesce(new.vendor_code, '') = '' then raise exception 'The vendor code is required.' using errcode = 'check_violation'; end if;
  when 'project' then
    if tg_op = 'INSERT' or new.project_code is distinct from old.project_code then new.project_code := btrim(new.project_code); end if;
    new.project_name := mfin.fn_mfin_norm_text(new.project_name);
    if new.project_name is null then raise exception 'The project name is required.' using errcode = 'check_violation'; end if;
    if coalesce(new.project_code, '') = '' then raise exception 'The project code is required.' using errcode = 'check_violation'; end if;
  when 'payment_term' then
    if tg_op = 'INSERT' or new.term_code is distinct from old.term_code then new.term_code := btrim(new.term_code); end if;
    new.term_name := mfin.fn_mfin_norm_text(new.term_name);
    if new.term_name is null then raise exception 'The payment term name is required.' using errcode = 'check_violation'; end if;
  when 'service_item' then
    if tg_op = 'INSERT' or new.item_code is distinct from old.item_code then new.item_code := btrim(new.item_code); end if;
    new.item_name := mfin.fn_mfin_norm_text(new.item_name);
    new.unit_code := upper(btrim(new.unit_code));
    new.billing_model_code := upper(btrim(new.billing_model_code));
    if new.item_name is null then raise exception 'The item name is required.' using errcode = 'check_violation'; end if;
    if coalesce(new.item_code, '') = '' then raise exception 'The item code is required.' using errcode = 'check_violation'; end if;
  end case;
  return new;
end $$;

revoke all on function mfin.fn_mfin_normalize_master_data() from public, anon, authenticated;

drop trigger if exists trg_mfin_normalize_customer on mfin.customer;
create trigger trg_mfin_normalize_customer before insert or update on mfin.customer
  for each row execute function mfin.fn_mfin_normalize_master_data();
drop trigger if exists trg_mfin_normalize_vendor on mfin.vendor;
create trigger trg_mfin_normalize_vendor before insert or update on mfin.vendor
  for each row execute function mfin.fn_mfin_normalize_master_data();
drop trigger if exists trg_mfin_normalize_project on mfin.project;
create trigger trg_mfin_normalize_project before insert or update on mfin.project
  for each row execute function mfin.fn_mfin_normalize_master_data();
drop trigger if exists trg_mfin_normalize_payment_term on mfin.payment_term;
create trigger trg_mfin_normalize_payment_term before insert or update on mfin.payment_term
  for each row execute function mfin.fn_mfin_normalize_master_data();
drop trigger if exists trg_mfin_normalize_service_item on mfin.service_item;
create trigger trg_mfin_normalize_service_item before insert or update on mfin.service_item
  for each row execute function mfin.fn_mfin_normalize_master_data();

-- Accounts: canonical name, trimmed code, and a parent that is in the same chart
-- and never the account itself or one of its descendants.
create or replace function mfin.fn_mfin_account_hierarchy_guard()
returns trigger
language plpgsql
security definer
set search_path = mfin, pg_temp
as $$
declare v_chart uuid; v_cursor uuid; v_depth int := 0;
begin
  if tg_op = 'INSERT' or new.account_code is distinct from old.account_code then new.account_code := btrim(new.account_code); end if;
  new.account_name := mfin.fn_mfin_norm_text(new.account_name);
  if new.account_name is null then raise exception 'The account name is required.' using errcode = 'check_violation'; end if;
  if coalesce(new.account_code, '') = '' then raise exception 'The account code is required.' using errcode = 'check_violation'; end if;
  if new.parent_account_id is null then return new; end if;
  if tg_op = 'UPDATE' and new.parent_account_id is not distinct from old.parent_account_id
     and new.chart_of_accounts_id = old.chart_of_accounts_id then return new; end if;
  if new.parent_account_id = new.id then
    raise exception 'An account cannot be its own parent.' using errcode = 'check_violation';
  end if;
  select chart_of_accounts_id into v_chart from mfin.account where id = new.parent_account_id;
  if v_chart is null or v_chart <> new.chart_of_accounts_id then
    raise exception 'The parent account must be in the same chart of accounts.' using errcode = 'check_violation';
  end if;
  v_cursor := new.parent_account_id;
  while v_cursor is not null loop
    if v_cursor = new.id then
      raise exception 'That parent would make the hierarchy loop back on itself.' using errcode = 'check_violation';
    end if;
    v_depth := v_depth + 1;
    exit when v_depth > 64;
    select parent_account_id into v_cursor from mfin.account where id = v_cursor;
  end loop;
  return new;
end $$;
revoke all on function mfin.fn_mfin_account_hierarchy_guard() from public, anon, authenticated;

drop trigger if exists trg_mfin_account_hierarchy on mfin.account;
create trigger trg_mfin_account_hierarchy before insert or update on mfin.account
  for each row execute function mfin.fn_mfin_account_hierarchy_guard();

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — service items and legal-entity currencies become usable
-- ═══════════════════════════════════════════════════════════════════════════════
-- Routed exactly like 20260930235000 / 238000: one privilege lookup per statement.
-- A service item's organization is its chart's; readers are its administrators and
-- anyone who writes invoices or bills (the line item picker).
drop policy if exists mfin_service_item_select on mfin.service_item;
create policy mfin_service_item_select on mfin.service_item for select to authenticated
  using (mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id) = any ((select mfin.fn_mfin_privileged_orgs(
    array['MFIN_ADM_SERVICE_ITEM','MFIN_ADM_COA','MFIN_MI_INVOICE','MFIN_MO_INVOICE'], 'READ'))::bigint[]));
drop policy if exists mfin_service_item_insert on mfin.service_item;
create policy mfin_service_item_insert on mfin.service_item for insert to authenticated
  with check (mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id) = any ((select mfin.fn_mfin_privileged_orgs(
    array['MFIN_ADM_SERVICE_ITEM'], 'CREATE'))::bigint[]));
drop policy if exists mfin_service_item_update on mfin.service_item;
create policy mfin_service_item_update on mfin.service_item for update to authenticated
  using (mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id) = any ((select mfin.fn_mfin_privileged_orgs(
    array['MFIN_ADM_SERVICE_ITEM'], 'UPDATE'))::bigint[]))
  with check (mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id) = any ((select mfin.fn_mfin_privileged_orgs(
    array['MFIN_ADM_SERVICE_ITEM'], 'UPDATE'))::bigint[]));
grant select, insert, update on mfin.service_item to authenticated;

-- Default accounts on a service item: same chart, active, postable, not control.
create or replace function mfin.fn_mfin_service_item_guard()
returns trigger
language plpgsql
security definer
set search_path = mfin, pg_temp
as $$
declare a record; v_col text; v_id uuid;
begin
  foreach v_col in array array['default_revenue_account_id','default_cogs_account_id'] loop
    v_id := case v_col when 'default_revenue_account_id' then new.default_revenue_account_id else new.default_cogs_account_id end;
    continue when v_id is null;
    select * into a from mfin.account where id = v_id;
    if a.id is null or a.chart_of_accounts_id <> new.chart_of_accounts_id then
      raise exception 'The default account must be in the item''s chart of accounts.' using errcode = 'check_violation';
    end if;
    if a.status <> 'ACTIVE' or not a.allow_posting or a.control_account then
      raise exception 'Account % cannot be a default: it must be active, postable and not a control account.', a.account_code
        using errcode = 'check_violation';
    end if;
  end loop;
  return new;
end $$;
revoke all on function mfin.fn_mfin_service_item_guard() from public, anon, authenticated;
drop trigger if exists trg_mfin_service_item_guard on mfin.service_item;
create trigger trg_mfin_service_item_guard before insert or update on mfin.service_item
  for each row execute function mfin.fn_mfin_service_item_guard();

-- Legal-entity currencies: read by the entity's administrators and the project
-- screen (billing currency picker); written by the entity's administrators.
drop policy if exists mfin_legal_entity_currency_select on mfin.legal_entity_currency;
create policy mfin_legal_entity_currency_select on mfin.legal_entity_currency for select to authenticated
  using (mfin.fn_mfin_org_of_legal_entity(legal_entity_id) = any ((select mfin.fn_mfin_privileged_orgs(
    array['MFIN_ADM_ENTITY','MFIN_ADM_PROJECT'], 'READ'))::bigint[]));
drop policy if exists mfin_legal_entity_currency_insert on mfin.legal_entity_currency;
create policy mfin_legal_entity_currency_insert on mfin.legal_entity_currency for insert to authenticated
  with check (mfin.fn_mfin_org_of_legal_entity(legal_entity_id) = any ((select mfin.fn_mfin_privileged_orgs(
    array['MFIN_ADM_ENTITY'], 'UPDATE'))::bigint[]));
drop policy if exists mfin_legal_entity_currency_update on mfin.legal_entity_currency;
create policy mfin_legal_entity_currency_update on mfin.legal_entity_currency for update to authenticated
  using (mfin.fn_mfin_org_of_legal_entity(legal_entity_id) = any ((select mfin.fn_mfin_privileged_orgs(
    array['MFIN_ADM_ENTITY'], 'UPDATE'))::bigint[]))
  with check (mfin.fn_mfin_org_of_legal_entity(legal_entity_id) = any ((select mfin.fn_mfin_privileged_orgs(
    array['MFIN_ADM_ENTITY'], 'UPDATE'))::bigint[]));
grant select, insert, update on mfin.legal_entity_currency to authenticated;

-- The functional currency is the legal entity's own and is never deactivated here;
-- a currency still used as an ACTIVE party's or project's default cannot be
-- deactivated either (its documents would have nowhere valid to point).
create or replace function mfin.fn_mfin_legal_entity_currency_guard()
returns trigger
language plpgsql
security definer
set search_path = mfin, pg_temp
as $$
declare v_functional char(3); v_active boolean;
begin
  select functional_currency_code into v_functional from mfin.legal_entity where id = new.legal_entity_id;
  if v_functional is null then raise exception 'Unknown legal entity.' using errcode = 'foreign_key_violation'; end if;
  if not exists (select 1 from mfin.currency where currency_code = new.currency_code and status = 'ACTIVE') then
    raise exception 'Currency % is not an active currency.', new.currency_code using errcode = 'check_violation';
  end if;
  if tg_op = 'UPDATE' and (new.legal_entity_id <> old.legal_entity_id or new.currency_code <> old.currency_code) then
    raise exception 'A currency activation cannot be moved; deactivate it and activate the other currency.' using errcode = 'check_violation';
  end if;
  new.is_functional := (new.currency_code = v_functional);
  v_active := new.status = 'ACTIVE';
  if new.is_functional and not v_active then
    raise exception 'The functional currency (%) cannot be deactivated.', v_functional using errcode = 'check_violation';
  end if;
  if not v_active and tg_op = 'UPDATE' and old.status = 'ACTIVE' and (
       exists (select 1 from mfin.customer where legal_entity_id = new.legal_entity_id and default_currency_code = new.currency_code and status = 'ACTIVE')
    or exists (select 1 from mfin.vendor where legal_entity_id = new.legal_entity_id and default_currency_code = new.currency_code and status = 'ACTIVE')
    or exists (select 1 from mfin.project where legal_entity_id = new.legal_entity_id and billing_currency_code = new.currency_code and status = 'ACTIVE')) then
    raise exception 'Currency % is still the default of an active customer, vendor or project in this legal entity.', new.currency_code
      using errcode = 'check_violation';
  end if;
  return new;
end $$;
revoke all on function mfin.fn_mfin_legal_entity_currency_guard() from public, anon, authenticated;
drop trigger if exists trg_mfin_legal_entity_currency_guard on mfin.legal_entity_currency;
create trigger trg_mfin_legal_entity_currency_guard before insert or update on mfin.legal_entity_currency
  for each row execute function mfin.fn_mfin_legal_entity_currency_guard();

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 5 — documents
-- ═══════════════════════════════════════════════════════════════════════════════
-- Invoice / bill header: an ACTIVE term of this organization, an ACTIVE party, and
-- the due date the SERVER calculates (invoice date + the term's due days).
create or replace function mfin.fn_mfin_document_header_guard()
returns trigger
language plpgsql
security definer
set search_path = mfin, pg_temp
as $$
declare t record; v_party_status text; v_party text;
begin
  select * into t from mfin.payment_term where id = new.payment_term_id;
  if t.id is null or t.organization_id <> new.organization_id then
    raise exception 'Unknown payment term.' using errcode = 'foreign_key_violation';
  end if;
  if tg_op = 'INSERT' then
    if t.status <> 'ACTIVE' then
      raise exception 'Payment term % is inactive.', t.term_code using errcode = 'check_violation';
    end if;
    if tg_table_name = 'ar_invoice' then
      select status, customer_code into v_party_status, v_party from mfin.customer where id = new.customer_id;
    else
      select status, vendor_code into v_party_status, v_party from mfin.vendor where id = new.vendor_id;
      new.vendor_invoice_number := btrim(new.vendor_invoice_number);
    end if;
    if v_party_status is distinct from 'ACTIVE' then
      raise exception '% % is inactive; activate it before creating a new document.',
        case tg_table_name when 'ar_invoice' then 'Customer' else 'Vendor' end, coalesce(v_party, '')
        using errcode = 'check_violation';
    end if;
  end if;
  if not mfin.fn_mfin_import_context() then
    new.due_date := new.invoice_date + t.due_days;
  elsif new.due_date < new.invoice_date then
    raise exception 'The due date is before the invoice date.' using errcode = 'check_violation';
  end if;
  return new;
end $$;
revoke all on function mfin.fn_mfin_document_header_guard() from public, anon, authenticated;
drop trigger if exists trg_mfin_ar_invoice_header_guard on mfin.ar_invoice;
create trigger trg_mfin_ar_invoice_header_guard before insert or update of invoice_date, due_date, payment_term_id on mfin.ar_invoice
  for each row execute function mfin.fn_mfin_document_header_guard();
drop trigger if exists trg_mfin_ap_invoice_header_guard on mfin.ap_invoice;
create trigger trg_mfin_ap_invoice_header_guard before insert or update of invoice_date, due_date, payment_term_id on mfin.ap_invoice
  for each row execute function mfin.fn_mfin_document_header_guard();

-- Invoice / bill lines: finite, non-negative numbers; a real description; an
-- account that is ACTIVE, postable, not a control account, in the document's own
-- legal entity, and of the right kind (AR: revenue; AP: expense, cost or a
-- non-control asset). The kind rule is relaxed only for the Import screen's
-- opening balances (3900 Opening Balance Equity).
create or replace function mfin.fn_mfin_document_line_guard()
returns trigger
language plpgsql
security definer
set search_path = mfin, pg_temp
as $$
declare a record; v_le uuid; v_chart_le uuid; v_account uuid; v_ok_kinds text[];
begin
  if new.quantity is null or new.quantity = 'NaN'::numeric or new.quantity <= 0 then
    raise exception 'Line %: the quantity must be greater than zero.', new.line_number using errcode = 'check_violation';
  end if;
  if new.unit_price is null or new.unit_price = 'NaN'::numeric or new.unit_price < 0 then
    raise exception 'Line %: the rate cannot be negative.', new.line_number using errcode = 'check_violation';
  end if;
  if new.tax_amount is null or new.tax_amount = 'NaN'::numeric or new.tax_amount < 0 then
    raise exception 'Line %: the tax cannot be negative.', new.line_number using errcode = 'check_violation';
  end if;
  new.description := mfin.fn_mfin_norm_text(new.description);
  if new.description is null then
    raise exception 'Line %: a description is required.', new.line_number using errcode = 'check_violation';
  end if;
  if tg_table_name = 'ar_invoice_line' then
    select legal_entity_id into v_le from mfin.ar_invoice where id = new.ar_invoice_id;
    v_account := new.revenue_account_id;
    v_ok_kinds := array['REVENUE'];
  else
    select legal_entity_id into v_le from mfin.ap_invoice where id = new.ap_invoice_id;
    v_account := new.expense_or_asset_account_id;
    v_ok_kinds := array['EXPENSE','COST_OF_REVENUE','ASSET'];
  end if;
  select ac.*, c.legal_entity_id chart_le into a
  from mfin.account ac join mfin.chart_of_accounts c on c.id = ac.chart_of_accounts_id where ac.id = v_account;
  if a.id is null then raise exception 'Line %: unknown account.', new.line_number using errcode = 'foreign_key_violation'; end if;
  if a.chart_le is not null and a.chart_le <> v_le then
    raise exception 'Line %: account % belongs to another legal entity.', new.line_number, a.account_code using errcode = 'check_violation';
  end if;
  if a.status <> 'ACTIVE' or not a.allow_posting then
    raise exception 'Line %: account % is inactive or does not accept postings.', new.line_number, a.account_code using errcode = 'check_violation';
  end if;
  if a.control_account then
    raise exception 'Line %: account % is a control account; it is posted by the system, not on a line.', new.line_number, a.account_code
      using errcode = 'check_violation';
  end if;
  if not mfin.fn_mfin_import_context() and not (a.account_type_code = any (v_ok_kinds)) then
    raise exception 'Line %: account % (%) is not a % account.', new.line_number, a.account_code, a.account_type_code,
      case tg_table_name when 'ar_invoice_line' then 'revenue' else 'expense, cost or asset' end using errcode = 'check_violation';
  end if;
  return new;
end $$;
revoke all on function mfin.fn_mfin_document_line_guard() from public, anon, authenticated;
drop trigger if exists trg_mfin_ar_invoice_line_guard on mfin.ar_invoice_line;
create trigger trg_mfin_ar_invoice_line_guard before insert on mfin.ar_invoice_line
  for each row execute function mfin.fn_mfin_document_line_guard();
drop trigger if exists trg_mfin_ap_invoice_line_guard on mfin.ap_invoice_line;
create trigger trg_mfin_ap_invoice_line_guard before insert on mfin.ap_invoice_line
  for each row execute function mfin.fn_mfin_document_line_guard();

-- Receipts / payments: an ACTIVE party, a bank or cash account (ACTIVE, postable,
-- non-control ASSET) and a payment method from this organization's code list.
create or replace function mfin.fn_mfin_settlement_guard()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare a record; v_party_status text; v_party text;
begin
  if tg_table_name = 'receipt' then
    select status, customer_code into v_party_status, v_party from mfin.customer where id = new.customer_id;
  else
    select status, vendor_code into v_party_status, v_party from mfin.vendor where id = new.vendor_id;
  end if;
  if v_party_status is distinct from 'ACTIVE' then
    raise exception '% % is inactive.', case tg_table_name when 'receipt' then 'Customer' else 'Vendor' end, coalesce(v_party, '')
      using errcode = 'check_violation';
  end if;
  select * into a from mfin.account where id = new.bank_or_cash_account_id;
  if a.id is null or a.status <> 'ACTIVE' or not a.allow_posting or a.control_account or a.account_type_code <> 'ASSET' then
    raise exception 'Account % is not a bank or cash account (it must be an active, postable, non-control asset).',
      coalesce(a.account_code, '?') using errcode = 'check_violation';
  end if;
  new.payment_method_code := upper(btrim(new.payment_method_code));
  new.reference_number := mfin.fn_mfin_norm_text(new.reference_number);
  if not exists (select 1 from admin.code_value v join admin.code_list l on l.id = v.code_list_id
                 where l.list_code = 'PAYMENT_METHOD' and upper(v.value_code) = new.payment_method_code
                   and v.status = 'ACTIVE' and (v.organization_id = new.organization_id or v.organization_id is null)) then
    raise exception 'Payment method % is not one of this organization''s active payment methods.', new.payment_method_code
      using errcode = 'check_violation';
  end if;
  return new;
end $$;
revoke all on function mfin.fn_mfin_settlement_guard() from public, anon, authenticated;
drop trigger if exists trg_mfin_receipt_guard on mfin.receipt;
create trigger trg_mfin_receipt_guard before insert on mfin.receipt
  for each row execute function mfin.fn_mfin_settlement_guard();
drop trigger if exists trg_mfin_payment_guard on mfin.payment;
create trigger trg_mfin_payment_guard before insert on mfin.payment
  for each row execute function mfin.fn_mfin_settlement_guard();

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 6 — journal lines
-- ═══════════════════════════════════════════════════════════════════════════════
alter table mfin.journal_entry_line
  add constraint journal_entry_line_amounts_chk check (
    debit_amount >= 0 and credit_amount >= 0 and debit_amount <> 'NaN'::numeric and credit_amount <> 'NaN'::numeric) not valid;
alter table mfin.journal_entry_line validate constraint journal_entry_line_amounts_chk;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 7 — idempotent creates
-- ═══════════════════════════════════════════════════════════════════════════════
-- A client sends `requestId` (a uuid it mints once per form submission). The first
-- call claims (organization, rpc, requestId) and stores its result; a retry by the
-- same caller gets that result back. A concurrent duplicate waits on the claim's
-- unique key and then reads the committed result; if the first call rolled back,
-- the retry simply runs. Keys are per caller: another user's key is refused.
create table if not exists mfin.document_request (
  organization_id bigint not null,
  rpc text not null,
  request_id uuid not null,
  requested_by uuid not null,
  result jsonb,
  created_at timestamptz not null default now(),
  primary key (organization_id, rpc, request_id)
);
alter table mfin.document_request enable row level security;
revoke all on mfin.document_request from public, anon, authenticated;
comment on table mfin.document_request is
  'Idempotency claims for the MFIN create RPCs (20260930239000). Internal: no client access, written only by the RPC wrappers.';

-- Returns the stored result for a repeated key, or NULL after claiming a new one.
create or replace function mfin.fn_mfin_request_claim(p_rpc text, p_key uuid)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint := admin.fn_caller_organization_id(); r record;
begin
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  insert into mfin.document_request (organization_id, rpc, request_id, requested_by)
  values (v_org, p_rpc, p_key, auth.uid())
  on conflict do nothing;
  if found then return null; end if;
  select * into r from mfin.document_request where organization_id = v_org and rpc = p_rpc and request_id = p_key;
  if r.requested_by <> auth.uid() then
    raise exception 'That request id belongs to another user.' using errcode = '42501';
  end if;
  if r.result is null then
    raise exception 'That request is still being processed.' using errcode = '55P03';
  end if;
  return r.result;
end $$;

create or replace function mfin.fn_mfin_request_complete(p_rpc text, p_key uuid, p_result jsonb)
returns void
language sql
security definer
set search_path = mfin, admin, pg_temp
as $$
  update mfin.document_request set result = p_result
  where organization_id = admin.fn_caller_organization_id() and rpc = p_rpc and request_id = p_key
$$;

create or replace function mfin.fn_mfin_request_key(p_payload jsonb)
returns uuid
language plpgsql
immutable
set search_path = pg_catalog, pg_temp
as $$
begin
  if p_payload is null or not (p_payload ? 'requestId') or nullif(btrim(p_payload->>'requestId'), '') is null then return null; end if;
  return (p_payload->>'requestId')::uuid;
exception when invalid_text_representation then
  raise exception 'requestId must be a uuid.' using errcode = 'invalid_parameter_value';
end $$;
revoke all on function mfin.fn_mfin_request_claim(text, uuid) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_request_complete(text, uuid, jsonb) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_request_key(jsonb) from public, anon, authenticated;

-- The reviewed create RPCs keep their bodies; they move to *_core and a thin
-- wrapper with the public name adds the key handling. Callers inside the database
-- (the Import screen) reach the wrapper by name and simply send no key.
alter function mfin.fn_mfin_create_ar_invoice(jsonb, jsonb) rename to fn_mfin_create_ar_invoice_core;
alter function mfin.fn_mfin_create_ap_invoice(jsonb, jsonb) rename to fn_mfin_create_ap_invoice_core;
alter function mfin.fn_mfin_create_receipt(jsonb) rename to fn_mfin_create_receipt_core;
alter function mfin.fn_mfin_create_payment(jsonb) rename to fn_mfin_create_payment_core;
alter function mfin.fn_mfin_create_manual_journal(jsonb, jsonb) rename to fn_mfin_create_manual_journal_core;
revoke all on function mfin.fn_mfin_create_ar_invoice_core(jsonb, jsonb) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_create_ap_invoice_core(jsonb, jsonb) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_create_receipt_core(jsonb) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_create_payment_core(jsonb) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_create_manual_journal_core(jsonb, jsonb) from public, anon, authenticated;

create or replace function mfin.fn_mfin_create_ar_invoice(p_header jsonb, p_lines jsonb)
returns uuid language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_key uuid := mfin.fn_mfin_request_key(p_header); v_prev jsonb; v_id uuid;
begin
  if v_key is null then return mfin.fn_mfin_create_ar_invoice_core(p_header - 'requestId', p_lines); end if;
  v_prev := mfin.fn_mfin_request_claim('AR_INVOICE', v_key);
  if v_prev is not null then return (v_prev->>'id')::uuid; end if;
  v_id := mfin.fn_mfin_create_ar_invoice_core(p_header - 'requestId', p_lines);
  perform mfin.fn_mfin_request_complete('AR_INVOICE', v_key, jsonb_build_object('id', v_id));
  return v_id;
end $$;

create or replace function mfin.fn_mfin_create_ap_invoice(p_header jsonb, p_lines jsonb)
returns uuid language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_key uuid := mfin.fn_mfin_request_key(p_header); v_prev jsonb; v_id uuid;
begin
  if v_key is null then return mfin.fn_mfin_create_ap_invoice_core(p_header - 'requestId', p_lines); end if;
  v_prev := mfin.fn_mfin_request_claim('AP_INVOICE', v_key);
  if v_prev is not null then return (v_prev->>'id')::uuid; end if;
  v_id := mfin.fn_mfin_create_ap_invoice_core(p_header - 'requestId', p_lines);
  perform mfin.fn_mfin_request_complete('AP_INVOICE', v_key, jsonb_build_object('id', v_id));
  return v_id;
end $$;

create or replace function mfin.fn_mfin_create_receipt(p_payload jsonb)
returns uuid language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_key uuid := mfin.fn_mfin_request_key(p_payload); v_prev jsonb; v_id uuid;
begin
  if v_key is null then return mfin.fn_mfin_create_receipt_core(p_payload - 'requestId'); end if;
  v_prev := mfin.fn_mfin_request_claim('RECEIPT', v_key);
  if v_prev is not null then return (v_prev->>'id')::uuid; end if;
  v_id := mfin.fn_mfin_create_receipt_core(p_payload - 'requestId');
  perform mfin.fn_mfin_request_complete('RECEIPT', v_key, jsonb_build_object('id', v_id));
  return v_id;
end $$;

create or replace function mfin.fn_mfin_create_payment(p_payload jsonb)
returns uuid language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_key uuid := mfin.fn_mfin_request_key(p_payload); v_prev jsonb; v_id uuid;
begin
  if v_key is null then return mfin.fn_mfin_create_payment_core(p_payload - 'requestId'); end if;
  v_prev := mfin.fn_mfin_request_claim('PAYMENT', v_key);
  if v_prev is not null then return (v_prev->>'id')::uuid; end if;
  v_id := mfin.fn_mfin_create_payment_core(p_payload - 'requestId');
  perform mfin.fn_mfin_request_complete('PAYMENT', v_key, jsonb_build_object('id', v_id));
  return v_id;
end $$;

create or replace function mfin.fn_mfin_create_manual_journal(p_header jsonb, p_lines jsonb)
returns jsonb language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_key uuid := mfin.fn_mfin_request_key(p_header); v_prev jsonb; v_out jsonb;
begin
  if v_key is null then return mfin.fn_mfin_create_manual_journal_core(p_header - 'requestId', p_lines); end if;
  v_prev := mfin.fn_mfin_request_claim('MANUAL_JOURNAL', v_key);
  if v_prev is not null then return v_prev; end if;
  v_out := mfin.fn_mfin_create_manual_journal_core(p_header - 'requestId', p_lines);
  perform mfin.fn_mfin_request_complete('MANUAL_JOURNAL', v_key, v_out);
  return v_out;
end $$;

revoke all on function mfin.fn_mfin_create_ar_invoice(jsonb, jsonb) from public, anon;
revoke all on function mfin.fn_mfin_create_ap_invoice(jsonb, jsonb) from public, anon;
revoke all on function mfin.fn_mfin_create_receipt(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_create_payment(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_create_manual_journal(jsonb, jsonb) from public, anon;
grant execute on function mfin.fn_mfin_create_ar_invoice(jsonb, jsonb) to authenticated;
grant execute on function mfin.fn_mfin_create_ap_invoice(jsonb, jsonb) to authenticated;
grant execute on function mfin.fn_mfin_create_receipt(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_create_payment(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_create_manual_journal(jsonb, jsonb) to authenticated;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 8 — batch allocation locks invoices in id order
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_allocate_receipt_many(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_item jsonb; v_out jsonb := '[]'::jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['receiptId','allocationDate','allocations'], 'The allocation batch');
  if jsonb_typeof(p_payload->'allocations') <> 'array' or jsonb_array_length(p_payload->'allocations') = 0 then
    raise exception 'At least one allocation is required.' using errcode = 'invalid_parameter_value';
  end if;
  -- ⚠️ ORDERED BY INVOICE ID (20260930239000): two overlapping batches lock the same
  --    invoices in the same order, so they queue instead of deadlocking.
  for v_item in select value from jsonb_array_elements(p_payload->'allocations') order by value->>'arInvoiceId' loop
    perform mfin.fn_mfin_assert_payload_keys(v_item, array['arInvoiceId','allocationAmount'], 'An allocation');
    v_out := v_out || jsonb_build_array(mfin.fn_mfin_allocate_receipt(jsonb_build_object(
      'receiptId', p_payload->>'receiptId', 'arInvoiceId', v_item->>'arInvoiceId',
      'allocationAmount', v_item->>'allocationAmount', 'allocationDate', p_payload->>'allocationDate')));
  end loop;
  return jsonb_build_object('allocations', v_out);
end $$;

create or replace function mfin.fn_mfin_allocate_payment_many(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_item jsonb; v_out jsonb := '[]'::jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['paymentId','allocationDate','allocations'], 'The allocation batch');
  if jsonb_typeof(p_payload->'allocations') <> 'array' or jsonb_array_length(p_payload->'allocations') = 0 then
    raise exception 'At least one allocation is required.' using errcode = 'invalid_parameter_value';
  end if;
  -- ⚠️ ORDERED BY BILL ID (20260930239000) — see fn_mfin_allocate_receipt_many.
  for v_item in select value from jsonb_array_elements(p_payload->'allocations') order by value->>'apInvoiceId' loop
    perform mfin.fn_mfin_assert_payload_keys(v_item, array['apInvoiceId','allocationAmount'], 'An allocation');
    v_out := v_out || jsonb_build_array(mfin.fn_mfin_allocate_payment(jsonb_build_object(
      'paymentId', p_payload->>'paymentId', 'apInvoiceId', v_item->>'apInvoiceId',
      'allocationAmount', v_item->>'allocationAmount', 'allocationDate', p_payload->>'allocationDate')));
  end loop;
  return jsonb_build_object('allocations', v_out);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 9 — navigation: Products & Services; W9_STATUS code list
-- ═══════════════════════════════════════════════════════════════════════════════
do $reg$
declare v_app bigint; v_module bigint; v_group bigint;
begin
  select application_id into v_app from admin.application where application_code = 'MFIN' and status = true;
  select module_id into v_module from admin.application_module where application_id = v_app and module_code = 'MFIN_ADMIN' and status = true;
  select interface_id into v_group from admin.application_interface
  where application_id = v_app and module_id = v_module and interface_code = 'MFIN_ADM_GRP_DELIVERY' and status = true;
  if v_app is null or v_module is null or v_group is null then
    raise exception 'MFIN / MFIN_ADMIN / MFIN_ADM_GRP_DELIVERY not found. Nothing was changed.';
  end if;
  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name,
     interface_description, interface_type, route, component_key, is_navigable, display_order, status)
  select v_app, v_module, v_group, 'MFIN_ADM_SERVICE_ITEM', 'Products & Services',
         'The products and services your invoices and bills are made of.',
         'PAGE', '/mfin/administration/products-services', 'mfin.administration.service_items', true, 20, true
  where not exists (select 1 from admin.application_interface where interface_code = 'MFIN_ADM_SERVICE_ITEM');
  update admin.application_interface set status = true, is_navigable = true, parent_interface_id = v_group,
    route = '/mfin/administration/products-services', component_key = 'mfin.administration.service_items'
  where interface_code = 'MFIN_ADM_SERVICE_ITEM';
end $reg$;

-- Mirror Chart of Accounts grants (the same people administer the chart's items).
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select distinct rip.role_id, si.interface_id, rip.privilege_id, rip.effect, true
from admin.role_interface_privilege rip
join admin.application_interface coa on coa.interface_id = rip.interface_id and coa.interface_code = 'MFIN_ADM_COA'
cross join admin.application_interface si
where si.interface_code = 'MFIN_ADM_SERVICE_ITEM' and rip.status
  and not exists (select 1 from admin.role_interface_privilege x
                  where x.role_id = rip.role_id and x.interface_id = si.interface_id and x.privilege_id = rip.privilege_id);
update admin.role_interface_privilege rip set status = true
from admin.application_interface si
where si.interface_id = rip.interface_id and si.interface_code = 'MFIN_ADM_SERVICE_ITEM' and not rip.status;

-- ⚠️ user_role rows are copied WITH auth_user_id when that column exists (Havi's
--    20260930230000_auth_uuid_identity_core makes it NOT NULL), so this file applies
--    before or after that migration.
do $mirror$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'user_role' and column_name = 'auth_user_id') then
    execute $q$
      insert into admin.user_role (user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status)
      select distinct ur.user_id, ur.auth_user_id, ur.role_id, ur.organization_id, si.application_id, si.module_id, si.interface_id, true
      from admin.user_role ur
      join admin.application_interface coa on coa.interface_id = ur.interface_id and coa.interface_code = 'MFIN_ADM_COA'
      cross join admin.application_interface si
      where si.interface_code = 'MFIN_ADM_SERVICE_ITEM' and ur.status
        and not exists (select 1 from admin.user_role x where x.user_id = ur.user_id and x.role_id = ur.role_id
                          and x.organization_id = ur.organization_id and x.interface_id = si.interface_id)$q$;
  else
    insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
    select distinct ur.user_id, ur.role_id, ur.organization_id, si.application_id, si.module_id, si.interface_id, true
    from admin.user_role ur
    join admin.application_interface coa on coa.interface_id = ur.interface_id and coa.interface_code = 'MFIN_ADM_COA'
    cross join admin.application_interface si
    where si.interface_code = 'MFIN_ADM_SERVICE_ITEM' and ur.status
      and not exists (select 1 from admin.user_role x where x.user_id = ur.user_id and x.role_id = ur.role_id
                        and x.organization_id = ur.organization_id and x.interface_id = si.interface_id);
  end if;
  update admin.user_role ur set status = true
  from admin.application_interface si
  where si.interface_id = ur.interface_id and si.interface_code = 'MFIN_ADM_SERVICE_ITEM' and not ur.status
    and exists (select 1 from admin.user_role c join admin.application_interface coa on coa.interface_id = c.interface_id
                where coa.interface_code = 'MFIN_ADM_COA' and c.status and c.user_id = ur.user_id and c.role_id = ur.role_id
                  and c.organization_id = ur.organization_id);
end $mirror$;

-- W-9 vocabulary. Code values are per organization, so the list joins the
-- organization defaults: the spec every new MFIN organization is provisioned from
-- gains four W9_STATUS rows (the reviewed 230000 spec is kept verbatim as *_base),
-- and every organization that already has MFIN books gets them now.
alter function mfin.fn_mfin_oob_code_value_spec() rename to fn_mfin_oob_code_value_spec_base;
create or replace function mfin.fn_mfin_oob_code_value_spec()
returns table (list_code text, list_name text, value_code text, value_label text, display_order integer, country_code text)
language sql
immutable
set search_path = mfin, pg_temp
as $$
  select * from mfin.fn_mfin_oob_code_value_spec_base()
  union all
  select * from (values
    ('W9_STATUS','W-9 Status','NOT_REQUIRED','Not required',10,null::text),
    ('W9_STATUS','W-9 Status','REQUESTED','Requested',20,null::text),
    ('W9_STATUS','W-9 Status','RECEIVED','Received',30,null::text),
    ('W9_STATUS','W-9 Status','EXPIRED','Expired',40,null::text)) w(list_code, list_name, value_code, value_label, display_order, country_code)
$$;
revoke all on function mfin.fn_mfin_oob_code_value_spec_base() from public, anon, authenticated;
revoke all on function mfin.fn_mfin_oob_code_value_spec() from public, anon;
grant execute on function mfin.fn_mfin_oob_code_value_spec() to authenticated;

do $w9$
declare v_list uuid; v_actor uuid := mfin.fn_mfin_system_actor(admin.fn_provider_organization_id());
begin
  select id into v_list from admin.code_list where upper(list_code) = 'W9_STATUS' order by created_at, id limit 1;
  if v_list is null then
    insert into admin.code_list (list_code, list_name, status, created_by, updated_by)
    values ('W9_STATUS', 'W-9 Status', 'ACTIVE', v_actor, v_actor) returning id into v_list;
  end if;
  insert into admin.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  select v_list, o.organization_id, s.value_code, s.value_label, s.display_order, 'ACTIVE', v_actor, v_actor
  from (select distinct organization_id from mfin.legal_entity) o
  cross join (select * from mfin.fn_mfin_oob_code_value_spec() where list_code = 'W9_STATUS') s
  where not exists (select 1 from admin.code_value x where x.code_list_id = v_list and x.organization_id = o.organization_id
                      and upper(x.value_code) = s.value_code);
end $w9$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- POST-CONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
begin
  if (select count(*) from pg_indexes where schemaname = 'mfin' and indexname in (
        'account_chart_code_norm_uq','customer_org_code_norm_uq','vendor_org_code_norm_uq','project_org_code_norm_uq',
        'payment_term_org_code_norm_uq','service_item_chart_code_norm_uq','legal_entity_currency_pair_uq',
        'legal_entity_currency_one_functional_uq','receipt_entity_number_norm_uq','payment_entity_number_norm_uq',
        'journal_entry_book_number_uq','ap_invoice_vendor_ref_norm_uq')) <> 12 then
    raise exception 'POST-CONDITION FAILED: expected 12 new unique indexes.';
  end if;
  if (select count(*) from pg_trigger where not tgisinternal and tgenabled = 'O' and tgname in (
        'trg_mfin_normalize_customer','trg_mfin_normalize_vendor','trg_mfin_normalize_project','trg_mfin_normalize_payment_term',
        'trg_mfin_normalize_service_item','trg_mfin_account_hierarchy','trg_mfin_service_item_guard',
        'trg_mfin_legal_entity_currency_guard','trg_mfin_ar_invoice_header_guard','trg_mfin_ap_invoice_header_guard',
        'trg_mfin_ar_invoice_line_guard','trg_mfin_ap_invoice_line_guard','trg_mfin_receipt_guard','trg_mfin_payment_guard')) <> 14 then
    raise exception 'POST-CONDITION FAILED: expected 14 enabled guard triggers.';
  end if;
  if (select count(*) from pg_policies where schemaname = 'mfin' and tablename in ('service_item','legal_entity_currency')
        and permissive = 'PERMISSIVE') <> 6 then
    raise exception 'POST-CONDITION FAILED: expected 3 service_item and 3 legal_entity_currency policies.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'mfin' and tablename in ('service_item','legal_entity_currency') and 'anon' = any (roles)) then
    raise exception 'POST-CONDITION FAILED: a new policy applies to anon.';
  end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)', 'execute')
     or not has_function_privilege('authenticated', 'mfin.fn_mfin_create_ar_invoice(jsonb,jsonb)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_create_ar_invoice(jsonb,jsonb)', 'execute') then
    raise exception 'POST-CONDITION FAILED: create RPC grants are wrong.';
  end if;
  if exists (select 1 from pg_proc p where p.pronamespace = 'mfin'::regnamespace and has_function_privilege('anon', p.oid, 'EXECUTE')) then
    raise exception 'POST-CONDITION FAILED: anon can execute an mfin routine.';
  end if;
  if has_table_privilege('authenticated', 'mfin.document_request', 'select') then
    raise exception 'POST-CONDITION FAILED: document_request is readable by clients.';
  end if;
  if (select count(*) from admin.application_interface where interface_code = 'MFIN_ADM_SERVICE_ITEM' and status and is_navigable) <> 1 then
    raise exception 'POST-CONDITION FAILED: MFIN_ADM_SERVICE_ITEM is not registered.';
  end if;
  if to_regprocedure('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)') is null
     or position('mfin.import_context' in (select prosrc from pg_proc where oid = 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)'::regprocedure)) = 0
     or has_function_privilege('authenticated', 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)', 'EXECUTE')
     or not has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: fn_mfin_import_run does not carry the import context.';
  end if;
  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

commit;
