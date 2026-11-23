-- Behaviour suite for 20261014120000 (project hierarchy/type, versioned budgets).
-- ⚠️ NEVER EXECUTED. Written against the migration source, syntax-checked only (pglast). NOT run against live.
-- WHERE TO RUN: a restored copy of live, AFTER this migration has been applied. Rolls everything back at the end.

begin;

create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;

do $$
declare
  v_admin uuid; v_org bigint := 3; v_le uuid; v_term uuid; v_ccy text; v_cust uuid;
  v_root uuid; v_child uuid; v_fy uuid; v_budget1 uuid; v_budget2 uuid;
begin
  select ur.auth_user_id into v_admin from admin.user_role ur join admin.role r on r.role_id = ur.role_id
  where r.role_code in ('DTS_CORE_ADMIN', 'PLATFORM_ADMINISTRATOR') and ur.status = true
    and admin.fn_user_holds_admin_role(ur.auth_user_id) limit 1;
  select le.id, le.functional_currency_code into v_le, v_ccy from mfin.legal_entity le where le.organization_id = v_org and le.status = 'ACTIVE' limit 1;
  select pt.id into v_term from mfin.payment_term pt where pt.organization_id = v_org and pt.status = 'ACTIVE' limit 1;
  select id into v_cust from mfin.customer where organization_id = v_org limit 1;
  select id into v_fy from mfin.fiscal_year fy join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id where fc.organization_id = v_org and fy.status_code = 'OPEN' limit 1;
  perform pg_temp.chk('0.1 fixtures resolved (admin, legal entity, payment term, customer, OPEN fiscal year)',
    v_admin is not null and v_le is not null and v_term is not null and v_cust is not null and v_fy is not null);

  -- ════════════════════════════════════════════════════════════════════════
  -- PART B: EXTERNAL requires a customer; INTERNAL requires no customer.
  -- ════════════════════════════════════════════════════════════════════════
  begin
    insert into mfin.project (organization_id, legal_entity_id, project_code, project_name, payment_term_id,
      billing_currency_code, project_type, billing_model, start_date, status, created_by, updated_by)
    values (v_org, v_le, 'ZZ-S4-EXT-NOCUST', 'bad external', v_term, v_ccy, 'EXTERNAL', 'TIME_AND_MATERIALS', current_date, 'ACTIVE', v_admin, v_admin);
    perform pg_temp.chk('B-01 an EXTERNAL project without a customer is rejected', false, 'insert succeeded; it should not have');
  exception when check_violation then
    perform pg_temp.chk('B-01 an EXTERNAL project without a customer is rejected', true);
  end;

  begin
    insert into mfin.project (organization_id, legal_entity_id, customer_id, project_code, project_name, payment_term_id,
      billing_currency_code, project_type, billing_model, start_date, status, created_by, updated_by)
    values (v_org, v_le, v_cust, 'ZZ-S4-INT-CUST', 'bad internal', v_term, v_ccy, 'INTERNAL', 'NON_BILLABLE', current_date, 'ACTIVE', v_admin, v_admin);
    perform pg_temp.chk('B-02 an INTERNAL project with a customer is rejected', false, 'insert succeeded; it should not have');
  exception when check_violation then
    perform pg_temp.chk('B-02 an INTERNAL project with a customer is rejected', true);
  end;

  -- ════════════════════════════════════════════════════════════════════════
  -- PART B: a project cannot be its own ancestor.
  -- ════════════════════════════════════════════════════════════════════════
  insert into mfin.project (organization_id, legal_entity_id, customer_id, project_code, project_name, payment_term_id,
    billing_currency_code, project_type, billing_model, start_date, status, created_by, updated_by)
  values (v_org, v_le, v_cust, 'ZZ-S4-ROOT', 'root', v_term, v_ccy, 'EXTERNAL', 'TIME_AND_MATERIALS', current_date, 'ACTIVE', v_admin, v_admin)
  returning id into v_root;
  insert into mfin.project (organization_id, legal_entity_id, customer_id, project_code, project_name, payment_term_id,
    billing_currency_code, project_type, billing_model, parent_project_id, start_date, status, created_by, updated_by)
  values (v_org, v_le, v_cust, 'ZZ-S4-CHILD', 'child', v_term, v_ccy, 'EXTERNAL', 'TIME_AND_MATERIALS', v_root, current_date, 'ACTIVE', v_admin, v_admin)
  returning id into v_child;
  perform pg_temp.chk('B-03 a normal parent/child pair is accepted', v_root is not null and v_child is not null);

  begin
    update mfin.project set parent_project_id = v_child where id = v_root;
    perform pg_temp.chk('B-04 making the root point at its own child (a 2-cycle) is rejected', false, 'update succeeded; it should not have');
  exception when check_violation then
    perform pg_temp.chk('B-04 making the root point at its own child (a 2-cycle) is rejected', true);
  end;

  begin
    update mfin.project set parent_project_id = v_root where id = v_root;
    perform pg_temp.chk('B-05 a project pointing directly at itself is rejected', false, 'update succeeded; it should not have');
  exception when check_violation then
    perform pg_temp.chk('B-05 a project pointing directly at itself is rejected', true);
  end;

  -- ════════════════════════════════════════════════════════════════════════
  -- PART C: two ACTIVE budget versions for one project/year are rejected; budget vs actual matches the ledger.
  -- ════════════════════════════════════════════════════════════════════════
  insert into mfin.project_budget (organization_id, project_id, fiscal_year_id, version, currency_code, status, created_by, updated_by)
  values (v_org, v_root, v_fy, 1, v_ccy, 'ACTIVE', v_admin, v_admin) returning id into v_budget1;
  perform pg_temp.chk('C-01 the first ACTIVE budget version is accepted', v_budget1 is not null);

  begin
    insert into mfin.project_budget (organization_id, project_id, fiscal_year_id, version, currency_code, status, created_by, updated_by)
    values (v_org, v_root, v_fy, 2, v_ccy, 'ACTIVE', v_admin, v_admin) returning id into v_budget2;
    perform pg_temp.chk('C-02 a second ACTIVE budget version for the same project/year is rejected', false, 'insert succeeded; it should not have');
  exception when unique_violation then
    perform pg_temp.chk('C-02 a second ACTIVE budget version for the same project/year is rejected', true);
  end;

  insert into mfin.project_budget_period (project_budget_id, quarter_number, cost_category, budget_amount, created_by, updated_by)
  values (v_budget1, 1, 'LABOUR', 75000, v_admin, v_admin);
  perform pg_temp.chk('C-03 a budget period with a quarter (not an accounting period) is accepted', true);

  begin
    insert into mfin.project_budget_period (project_budget_id, quarter_number, accounting_period_id, cost_category, budget_amount, created_by, updated_by)
    values (v_budget1, 1, (select id from mfin.accounting_period limit 1), 'LABOUR', 1000, v_admin, v_admin);
    perform pg_temp.chk('C-04 a budget period naming BOTH a quarter and an accounting period is rejected', false, 'insert succeeded; it should not have');
  exception when check_violation then
    perform pg_temp.chk('C-04 a budget period naming both a quarter and an accounting period is rejected', true);
  end;

  perform pg_temp.chk('C-05 budget vs actual for a brand-new project with no postings is zero actual (REHEARSAL: confirm against a project with real postings on first run)',
    (select coalesce(sum(actual_amount), 0) from mfin.v_project_budget_vs_actual where project_id = v_root) = 0);

  -- ════════════════════════════════════════════════════════════════════════
  -- PART F: isolation for the two new tables.
  -- ════════════════════════════════════════════════════════════════════════
  perform pg_temp.chk('F-01 project_budget carries a RESTRICTIVE isolation policy',
    exists (select 1 from pg_policies where schemaname = 'mfin' and tablename = 'project_budget'
            and policyname = 'mfin_active_organization_only' and permissive = 'RESTRICTIVE'));
  perform pg_temp.chk('F-02 project_budget_period carries a RESTRICTIVE isolation policy reaching org via project_budget_id',
    exists (select 1 from pg_policies where schemaname = 'mfin' and tablename = 'project_budget_period'
            and policyname = 'mfin_active_organization_only' and permissive = 'RESTRICTIVE'
            and qual ilike '%fn_mfin_org_of_project_budget%'));
end $$;

select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
