-- ============================================================================
-- MFIN OOB FOUNDATION — the schema the Simple Consulting configuration needs.
-- Forward-only. Rollback: supabase/rollbacks/20260923100000_mfin_oob_foundation_rollback.sql
-- ============================================================================
--
-- This migration carries PART A of the proposed "Simple Consulting OOB
-- configuration v2", corrected against the live contract as reported by
-- supabase/probes/mfin_simple_consulting_oob_probe_live_20260916.txt.
--
-- What it does NOT do, deliberately:
--
--   · it seeds NO data. Not a currency, not a country, not a code value. The
--     draft's PART B inserted into `currency` and `country` with a column list
--     nobody has verified against the live schema, stamped `created_by` with
--     "whichever app_user happens to sort first", and would have failed or
--     falsified an audit trail. Org-scoped seeding belongs to the provisioning
--     function (20260923110000); global reference data stays an operator
--     procedure (supabase/RUNBOOK.md).
--
--   · it adds NO trigger on ar_invoice / ap_invoice. The draft's
--     `fn_set_invoice_due_date` fires only when `due_date IS NULL`, and the
--     canonical RPCs raise 'A due date is required.' BEFORE the INSERT
--     (20260914100000:417 and :577) while direct INSERT is revoked from
--     `authenticated`. The trigger is therefore unreachable from the product
--     and would be a second, divergent source of truth. Due-date derivation
--     belongs inside the RPCs; see the report and the deferred migration
--     20260923120000.
--
-- ============================================================================
-- ⚠️ PRECONDITIONS. Asserted, not assumed.
-- ============================================================================

do $$
declare v_type text; v_len int;
begin
  if to_regclass('mfin.account') is null
     or to_regclass('mfin.chart_of_accounts') is null
     or to_regclass('mfin.legal_entity') is null
     or to_regclass('mfin.currency') is null
     or to_regclass('admin.code_value') is null
     or to_regclass('admin.country') is null then
    raise exception 'MFIN core tables are missing; this migration expects the MFIN schema to exist.';
  end if;

  -- ⚠️ THE FOREIGN KEY BELOW WILL NOT BUILD IF THE TYPES DISAGREE. PostgreSQL
  --    refuses a foreign key whose key columns are of incompatible types, and
  --    "character" vs "text" is such a pair. The live probe reports
  --    legal_entity.functional_currency_code as `character`; this asserts the
  --    width so `legal_entity_currency.currency_code` is declared to match
  --    rather than guessed at.
  select data_type, character_maximum_length into v_type, v_len
  from information_schema.columns
  where table_schema = 'mfin' and table_name = 'currency' and column_name = 'currency_code';

  if v_type is distinct from 'character' or coalesce(v_len, 0) <> 3 then
    raise exception
      'currency.currency_code is %(%), not character(3). Adjust legal_entity_currency.currency_code to match before applying.',
      coalesce(v_type, '<missing>'), coalesce(v_len::text, 'n/a');
  end if;
end $$;

-- ============================================================================
-- 1. ACCOUNT POSTING AND DIMENSION FLAGS
-- ============================================================================
--
-- ⚠️ FOUR DISTINCT IDEAS. The draft collapsed the first two, and that is the
--    defect this section exists to prevent:
--
--      HEADER / GROUP    allow_posting = false. A node in the tree. Nothing
--                        may post to it, by anyone, ever.
--      POSTABLE          allow_posting = true.
--      CONTROL           control_account = true. The balance is owned by a
--                        subledger (AR, AP, undeposited funds, suspense).
--                        A control account is POSTABLE — the subledger posts
--                        to it — it simply must not be posted to by hand.
--      MANUAL-RESTRICTED allow_manual_posting = false. No manual journal may
--                        touch it. Every control account is manual-restricted;
--                        not every manual-restricted account is a control
--                        account (a system clearing account may be neither).
--
-- ⚠️ `control_account = true WHERE allow_posting = false`, which the draft did,
--    is false in both directions: it labels the three group headers as control
--    accounts, and it labels no actual control account, because AR and AP are
--    postable. The CHECK constraint below makes that statement impossible to
--    write again.
--
-- ⚠️ AND MFIN ALREADY HAS A CONTROL-ACCOUNT MARKER. `customer.receivable_account_id`
--    and `vendor.payable_account_id` are what `loadControlAccountIds()` reads to
--    keep a settlement from posting into the balance it clears
--    (src/features/mfin/services/mfin-settlement-options.ts:123-131). This flag
--    is additive to that, never a replacement: the party reference says WHICH
--    account a party settles through; the flag says WHAT KIND of account it is.

alter table mfin.account
  add column if not exists control_account         boolean not null default false,
  add column if not exists allow_manual_posting    boolean not null default true,
  add column if not exists customer_required       boolean not null default false,
  add column if not exists vendor_required         boolean not null default false,
  add column if not exists project_required        boolean not null default false,
  add column if not exists department_required     boolean not null default false,
  add column if not exists resource_required       boolean not null default false,
  add column if not exists tax_code_required       boolean not null default false,
  add column if not exists reconciliation_required boolean not null default false;

-- ⚠️ BACKFILL BEFORE THE CONSTRAINT, or the constraint fails on the first
--    existing header account. A non-postable account cannot be manually posted
--    to, so this asserts nothing new about anybody's data.
update mfin.account
   set allow_manual_posting = false
 where allow_posting = false and allow_manual_posting;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'account_posting_semantics_chk'
      and conrelid = 'mfin.account'::regclass
  ) then
    alter table mfin.account
      add constraint account_posting_semantics_chk check (
        -- A header allows no posting of any kind.
        (allow_posting or not allow_manual_posting)
        -- A control account receives subledger postings, so it must be postable.
        and (not control_account or allow_posting)
        -- A control account is never hand-posted.
        and (not control_account or not allow_manual_posting)
      );
  end if;
end $$;

comment on column mfin.account.control_account is
  'The balance is owned by a subledger (AR/AP/undeposited/suspense). Postable by the subledger, never by hand. NOT the same as a non-posting header — see account_posting_semantics_chk.';
comment on column mfin.account.allow_manual_posting is
  'Whether a manual journal may post here. False for every control account and for any account a process owns.';
comment on column mfin.account.reconciliation_required is
  'The account is reconciled against an external statement or a subledger balance.';

-- ⚠️ THE TARGET OF A COMPOSITE FOREIGN KEY. `service_item` below points at two
--    accounts and must be unable to point at an account in another legal
--    entity's chart. PostgreSQL enforces that structurally only if the pair
--    (id, chart_of_accounts_id) is unique — which it is, `id` being the PK —
--    but the constraint has to be DECLARED for a foreign key to reference it.
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'account_id_chart_of_accounts_id_key'
      and conrelid = 'mfin.account'::regclass
  ) then
    alter table mfin.account
      add constraint account_id_chart_of_accounts_id_key unique (id, chart_of_accounts_id);
  end if;
end $$;

-- ============================================================================
-- 2. COUNTRY SCOPING FOR CODE VALUES
-- ============================================================================
-- ⚠️ NULLABLE ON PURPOSE. NULL means "every country", which is what a payment
--    method like CHECK or WIRE is. A country pack (UPI, NEFT) carries the id.
--    The live probe confirms the column does not exist today, so no backfill
--    question arises: every existing row means "universal", and there are no
--    existing rows.
alter table admin.code_value
  add column if not exists country_id bigint;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'fk_code_value_country_id'
      and conrelid = 'admin.code_value'::regclass
  ) then
    alter table admin.code_value
      add constraint fk_code_value_country_id
      foreign key (country_id) references admin.country(country_id);
  end if;
end $$;

comment on column admin.code_value.country_id is
  'NULL = the value applies in every country. Set = the value belongs to that country''s pack only.';

-- ============================================================================
-- 3. SERVICE ITEM — SCOPED BY CHART, NOT BY ORGANIZATION
-- ============================================================================
--
-- ⚠️ THE DRAFT SCOPED THIS TABLE BY `organization_id` AND FOREIGN-KEYED ITS TWO
--    ACCOUNTS TO `account(id)`. Accounts belong to a chart; a chart belongs to
--    ONE legal entity. So in an organization with two legal entities the draft
--    allowed — and, because its uniqueness was (organization_id, item_code),
--    actively caused — this:
--
--        provision(LE_A) → creates SVC-CONSULT-HR → revenue account 4010 in A's chart
--        provision(LE_B) → "SVC-CONSULT-HR already exists for this organization"
--                          → B's items are never created, and every invoice B
--                            raises from the catalogue posts into A's revenue.
--
-- ⚠️ THE FIX IS STRUCTURAL, NOT PROCEDURAL. Scoping by `chart_of_accounts_id`
--    and pointing the two account FKs at the composite key (id,
--    chart_of_accounts_id) makes a cross-chart mapping impossible to insert —
--    the database refuses it, rather than a convention asking people not to.
--
-- ⚠️ AND IT IS THE MODEL MFIN ALREADY USES. `account` carries no
--    `organization_id` either: its tenancy is resolved through its chart
--    (`fn_mfin_org_of_chart_of_accounts`), and its RLS policies are written
--    that way. This table is one more leaf on that same branch, so it inherits
--    the same policy shape and the same interface grant.

create table if not exists mfin.service_item (
  id                          uuid        not null default gen_random_uuid(),
  chart_of_accounts_id        uuid        not null,
  item_code                   text        not null,
  item_name                   text        not null,
  -- Free text for now, matching `account_type_code` and `w9_status`: the
  -- vocabularies live in code_value (UNIT_OF_MEASURE / BILLING_MODEL) and
  -- nothing in the database forces a join yet. A FK here would be a contract
  -- decision nobody has taken.
  unit_code                   text        not null,
  billing_model_code          text        not null,
  default_revenue_account_id  uuid,
  default_cogs_account_id     uuid,
  project_required            boolean     not null default true,
  status                      text        not null default 'ACTIVE',
  created_at                  timestamptz not null default now(),
  created_by                  uuid        not null,
  updated_at                  timestamptz not null default now(),
  updated_by                  uuid        not null,
  constraint service_item_pkey primary key (id),
  constraint fk_service_item_chart
    foreign key (chart_of_accounts_id) references mfin.chart_of_accounts(id),
  -- ⚠️ COMPOSITE. This is the whole point of the table's shape: the account and
  --    the item must name the SAME chart, so an item can only ever map to its
  --    own legal entity's accounts.
  constraint fk_service_item_revenue_account
    foreign key (default_revenue_account_id, chart_of_accounts_id)
    references mfin.account(id, chart_of_accounts_id),
  constraint fk_service_item_cogs_account
    foreign key (default_cogs_account_id, chart_of_accounts_id)
    references mfin.account(id, chart_of_accounts_id)
);

-- ⚠️ CASE-INSENSITIVE, because every other code in MFIN is `citext` and an
--    operator who types `svc-fixed` after seeding `SVC-FIXED` means the same
--    item. Declared as an expression index rather than by using citext here,
--    so the migration does not depend on where that extension is installed.
create unique index if not exists service_item_chart_code_uq
  on mfin.service_item (chart_of_accounts_id, upper(item_code));

comment on table mfin.service_item is
  'Billable products and services. Scoped by chart of accounts — therefore by legal entity — so its default accounts can never belong to another entity''s chart.';

-- ============================================================================
-- 4. LEGAL ENTITY CURRENCY
-- ============================================================================
--
-- ⚠️ THE DRAFT DECLARED `currency_code character NOT NULL`. Unqualified
--    `character` is `character(1)`: every insert of 'USD' would have been
--    rejected as too long. The width is asserted in the preconditions above and
--    declared explicitly here.
--
-- ⚠️ AND IT HAD NO INVARIANT AT ALL. Nothing stopped two rows claiming to be
--    functional, or a functional row being INACTIVE. Both are enforced below,
--    because the draft's own rerun path produced the first of them: change a
--    legal entity's functional currency and provision again, and its block
--    inserts a SECOND is_functional row.

create table if not exists mfin.legal_entity_currency (
  id               uuid         not null default gen_random_uuid(),
  legal_entity_id  uuid         not null,
  currency_code    character(3) not null,
  is_functional    boolean      not null default false,
  status           text         not null default 'ACTIVE',
  created_at       timestamptz  not null default now(),
  created_by       uuid         not null,
  updated_at       timestamptz  not null default now(),
  updated_by       uuid         not null,
  constraint legal_entity_currency_pkey primary key (id),
  constraint legal_entity_currency_key unique (legal_entity_id, currency_code),
  constraint fk_lec_legal_entity
    foreign key (legal_entity_id) references mfin.legal_entity(id),
  constraint fk_lec_currency
    foreign key (currency_code) references mfin.currency(currency_code),
  -- A currency the entity reports in cannot be switched off while it is the
  -- one the books are kept in.
  constraint legal_entity_currency_functional_active_chk
    check (not is_functional or status = 'ACTIVE')
);

-- Exactly one functional currency per legal entity. A partial unique index is
-- the only shape that says "at most one TRUE" without forbidding many FALSEs.
create unique index if not exists legal_entity_currency_one_functional_uq
  on mfin.legal_entity_currency (legal_entity_id)
  where is_functional;

comment on table mfin.legal_entity_currency is
  'Every currency a legal entity may transact in. Exactly one row per entity carries is_functional, and it must agree with legal_entity.functional_currency_code — asserted by fn_mfin_assert_functional_currency.';

-- ⚠️ AGREEMENT WITH `legal_entity` IS CHECKED, NOT ASSUMED. A CHECK cannot
--    reach another table, and a FK cannot express "these two must be the same
--    currency", so this is a trigger. It fires on the row being written, which
--    is the only place the two can be compared honestly.
create or replace function mfin.fn_mfin_assert_functional_currency()
returns trigger
language plpgsql
set search_path = mfin, pg_temp
as $$
declare v_functional character(3);
begin
  if not new.is_functional then return new; end if;

  select le.functional_currency_code into v_functional
  from mfin.legal_entity le
  where le.id = new.legal_entity_id;

  if v_functional is distinct from new.currency_code then
    raise exception
      'Currency % cannot be marked functional for this legal entity: its functional currency is %.',
      new.currency_code, coalesce(v_functional, '<none>');
  end if;
  return new;
end $$;

drop trigger if exists trg_lec_assert_functional on mfin.legal_entity_currency;
create trigger trg_lec_assert_functional
  before insert or update on mfin.legal_entity_currency
  for each row execute function mfin.fn_mfin_assert_functional_currency();

-- ============================================================================
-- 5. TENANCY HELPER FOR legal_entity_currency
-- ============================================================================
-- Mirrors `fn_mfin_org_of_chart_of_accounts`, which the live `account` policies
-- already use for exactly this purpose: resolve the owning organization of a
-- row whose tenancy is held by its parent.
create or replace function mfin.fn_mfin_org_of_legal_entity(p_legal_entity_id uuid)
returns bigint
language sql
stable
security definer
set search_path = mfin, pg_temp
as $$
  select le.organization_id from mfin.legal_entity le where le.id = p_legal_entity_id
$$;

revoke all on function mfin.fn_mfin_org_of_legal_entity(uuid) from public;
grant execute on function mfin.fn_mfin_org_of_legal_entity(uuid) to authenticated, service_role;

-- ============================================================================
-- 6. ROW LEVEL SECURITY
-- ============================================================================
--
-- ⚠️ THE DRAFT ENABLED RLS AND WROTE NO POLICIES, THEN REVOKED EVERY GRANT.
--    That is not "locked down pending the real rollout" — it is a table no
--    authenticated session can ever read, which is precisely the state that
--    forces somebody to reach for a service-role client. Both tables get the
--    same policy shape as the MFIN tables they hang off, and the same grants.
--
--    service_item        → MFIN_ADM_COA, via the chart, exactly like `account`.
--    legal_entity_currency → MFIN_ADM_ENTITY, via the legal entity.
--
-- ⚠️ NO DELETE, ON EITHER. Nothing in this product deletes master data — the
--    gateway exposes no delete and `mfin-master-data.gateway.test.ts` asserts
--    that as a property. Deactivation is `status`.

alter table mfin.service_item enable row level security;
alter table mfin.legal_entity_currency enable row level security;

drop policy if exists mfin_service_item_select on mfin.service_item;
create policy mfin_service_item_select on mfin.service_item
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id),
           array['MFIN_ADM_COA'], 'READ'));

drop policy if exists mfin_service_item_insert on mfin.service_item;
create policy mfin_service_item_insert on mfin.service_item
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id),
                array['MFIN_ADM_COA'], 'CREATE'));

drop policy if exists mfin_service_item_update on mfin.service_item;
create policy mfin_service_item_update on mfin.service_item
  for update to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id),
           array['MFIN_ADM_COA'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id),
                array['MFIN_ADM_COA'], 'UPDATE'));

drop policy if exists mfin_legal_entity_currency_select on mfin.legal_entity_currency;
create policy mfin_legal_entity_currency_select on mfin.legal_entity_currency
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_legal_entity(legal_entity_id),
           array['MFIN_ADM_ENTITY'], 'READ'));

drop policy if exists mfin_legal_entity_currency_insert on mfin.legal_entity_currency;
create policy mfin_legal_entity_currency_insert on mfin.legal_entity_currency
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_legal_entity(legal_entity_id),
                array['MFIN_ADM_ENTITY'], 'CREATE'));

drop policy if exists mfin_legal_entity_currency_update on mfin.legal_entity_currency;
create policy mfin_legal_entity_currency_update on mfin.legal_entity_currency
  for update to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_legal_entity(legal_entity_id),
           array['MFIN_ADM_ENTITY'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_legal_entity(legal_entity_id),
                array['MFIN_ADM_ENTITY'], 'UPDATE'));

revoke all on mfin.service_item from public, anon;
revoke all on mfin.legal_entity_currency from public, anon;
grant select, insert, update on mfin.service_item to authenticated;
grant select, insert, update on mfin.legal_entity_currency to authenticated;
grant all on mfin.service_item to service_role;
grant all on mfin.legal_entity_currency to service_role;
