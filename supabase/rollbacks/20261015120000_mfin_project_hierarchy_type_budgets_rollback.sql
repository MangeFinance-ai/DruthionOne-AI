-- Rollback for 20261014120000_mfin_project_hierarchy_type_budgets.sql
-- ⚠️ IRREVERSIBLE DATA NOTE: project_budget/project_budget_period rows are DROPPED WITH THEIR TABLES. Any budget
-- entered after this migration applied is lost on rollback -- confirm nothing real depends on them first.
-- NOT APPLIED to any database.

begin;

drop view if exists mfin.v_project_budget_vs_actual;
drop table if exists mfin.project_budget_period;
drop table if exists mfin.project_budget;
drop function if exists mfin.fn_mfin_org_of_project_budget(uuid);

drop trigger if exists trg_mfin_guard_ar_invoice_line_project on mfin.ar_invoice_line;
drop function if exists mfin.fn_mfin_guard_billing_document_project();
drop trigger if exists trg_mfin_guard_project_hierarchy on mfin.project;
drop function if exists mfin.fn_mfin_guard_project_hierarchy();

alter table mfin.project drop constraint if exists mfin_project_type_customer_check;
alter table mfin.project drop constraint if exists mfin_project_billing_model_check;
alter table mfin.project drop constraint if exists mfin_project_type_check;
alter table mfin.project alter column billing_model drop not null;
alter table mfin.project alter column project_type drop not null;
alter table mfin.project drop column if exists parent_project_id;
-- project_type/billing_model columns themselves are left in place (bare, nullable) if 20261014110000 (Part A) is
-- still applied and still needs them; that migration's own rollback drops them. Dropping here unconditionally
-- would break Part A if only this migration is rolled back while Part A stays applied.

commit;

notify pgrst, 'reload schema';
