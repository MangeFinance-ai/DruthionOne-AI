-- Rollback for 20260923100000_mfin_oob_foundation.sql
--
-- ⚠️ THIS IS DESTRUCTIVE AND ONLY PARTLY REVERSIBLE. Dropping a column drops
--    its data. If anyone has set `control_account`, `reconciliation_required`
--    or any of the dimension flags on a real chart, running this discards those
--    decisions and no later migration can recover them. Likewise
--    `service_item` and `legal_entity_currency`: every row goes.
--
--    Run it only to undo an apply that has not been used yet. If the tables
--    hold rows somebody entered, the honest move is a forward migration that
--    changes the shape, not this.
--
-- Order matters: dependants first, then the objects they hang off.

\set ON_ERROR_STOP on

-- 1. The two new tables, with their policies and triggers.
drop trigger if exists trg_lec_assert_functional on mfin.legal_entity_currency;
drop function if exists mfin.fn_mfin_assert_functional_currency();

drop policy if exists mfin_legal_entity_currency_select on mfin.legal_entity_currency;
drop policy if exists mfin_legal_entity_currency_insert on mfin.legal_entity_currency;
drop policy if exists mfin_legal_entity_currency_update on mfin.legal_entity_currency;
drop policy if exists mfin_service_item_select on mfin.service_item;
drop policy if exists mfin_service_item_insert on mfin.service_item;
drop policy if exists mfin_service_item_update on mfin.service_item;

-- ⚠️ `service_item` is dropped BEFORE the unique constraint it references. The
--    composite foreign key depends on account_id_chart_of_accounts_id_key, and
--    dropping that first would either fail or force a CASCADE that takes the
--    table with it silently.
drop table if exists mfin.service_item;
drop table if exists mfin.legal_entity_currency;

drop function if exists mfin.fn_mfin_org_of_legal_entity(uuid);

-- 2. The account changes.
alter table mfin.account drop constraint if exists account_posting_semantics_chk;
alter table mfin.account drop constraint if exists account_id_chart_of_accounts_id_key;

alter table mfin.account
  drop column if exists control_account,
  drop column if exists allow_manual_posting,
  drop column if exists customer_required,
  drop column if exists vendor_required,
  drop column if exists project_required,
  drop column if exists department_required,
  drop column if exists resource_required,
  drop column if exists tax_code_required,
  drop column if exists reconciliation_required;

-- 3. The code_value change.
alter table admin.code_value drop constraint if exists fk_code_value_country_id;
alter table admin.code_value drop column if exists country_id;
