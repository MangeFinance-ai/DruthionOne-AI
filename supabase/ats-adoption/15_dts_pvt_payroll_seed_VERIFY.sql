-- READ-ONLY verify for 15_dts_pvt_payroll_seed_PROPOSED.sql. Selects only; changes nothing.

-- 1. The six component rows for DTS PVT LTD (organization 181).
select component_category, display_order, component_label, component_type, calculation_method,
       percentage, borne_by, is_statutory, statutory_code, effective_from, is_active
from wfo.wfo_payroll_component_config
where organization_id = 181
order by component_category, display_order;

-- 2. The seven compensation rows, one per payslip component.
select e.employee_number, e.first_name, e.last_name, c.compensation_type, c.amount,
       c.currency_code, c.effective_from, c.effective_to, c.status
from wfo.wfo_employee_compensation c
join wfo.wfo_employee e on e.employee_id = c.employee_id
where c.organization_id = 181
order by e.employee_number, c.compensation_type;

-- 3. Payslip totals recomputed from the stored rows, in the DTS payslip layout:
--    The wellbeing subsidy is an ordinary earning inside gross; net payable = gross - TDS.
--    Expected with 18 percent TDS (gross / TDS / net): Udaya 18000 / 3240 / 14760; Poorna 10000 / 1800 / 8200.
with pay as (
  select c.employee_id,
         sum(c.amount) as gross
  from wfo.wfo_employee_compensation c
  where c.organization_id = 181 and c.status and c.effective_to is null
  group by c.employee_id
), tds as (
  select percentage
  from wfo.wfo_payroll_component_config
  where organization_id = 181 and component_type = 'tds' and is_active
)
select e.employee_number,
       e.first_name || ' ' || e.last_name as employee,
       p.gross,
       round(p.gross * t.percentage / 100, 2) as tds_amount,
       p.gross - round(p.gross * t.percentage / 100, 2) as net_payable
from pay p
join wfo.wfo_employee e on e.employee_id = p.employee_id
cross join tds t
order by e.employee_number;

-- 4. Nothing else was touched: no runs or payslips for organization 181 (both should be 0).
select (select count(*) from wfo.wfo_payroll_run where organization_id = 181) as runs,
       (select count(*) from wfo.wfo_payslip where organization_id = 181) as payslips;
