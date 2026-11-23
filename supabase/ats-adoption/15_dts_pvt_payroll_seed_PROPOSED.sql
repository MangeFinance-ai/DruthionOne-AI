-- PROPOSED -- NOT APPLIED. DTS PVT LTD (organization 181, INR) payroll seed: the payroll component
-- set plus each employee's pay structure, taken from the owner's payslips. Lives outside
-- supabase/migrations/ on purpose so nothing auto-applies it. On approval it is promoted to a
-- timestamped migration (identical copy) with its rollback in supabase/rollbacks/.
-- Rollback:    supabase/ats-adoption/rollbacks/15_dts_pvt_payroll_seed_PROPOSED_rollback.sql
-- Read-only verify (run after applying): supabase/ats-adoption/15_dts_pvt_payroll_seed_VERIFY.sql
--
-- SOURCES (owner-provided 2026-10-30)
--   DTS_Payslip_Uday_August_2026_SAMPLE.pdf   Basic 5,000 | HRA 2,000 | Transport 6,000 | wellbeing subsidy 5,000 (gross 18,000 with the subsidy as an earning)
--   Salary_slip_Poorna_S.pdf (April 2026)     Basic 5,000 | HRA 2,000 | Other allowances 3,000 | gross 10,000
--   DTS_Payslip_Hemant_August_2026_SAMPLE.pdf Basic 15,000 | HRA 3,000 | Transport 2,000 | gross 20,000 | subsidy 5,000
--                                             (NOT seeded: no Hemant/Hemanth row exists in wfo.wfo_employee)
--   DTS_Finance_Ledger "Clients and Rates" / "AP": used for the employee list only. Its Payroll
--                                             amounts carry no currency and do not agree with the payslips
--                                             (e.g. Hemanth 436/439 against a 25,000 INR payslip), so none
--                                             of them is used as a salary.
--
-- WHAT THIS FILE DOES
--   1. Six payroll component rows for organization 181 (four earnings, Professional Tax, TDS).
--   2. Seven compensation rows: Udaya Dwibhasyam (4) and Poorna Chodavarapu (3), in INR, one row
--      per payslip component, so the payslip numbers are stored exactly and sum back to the slip.
--
-- DECISIONS THE OWNER SHOULD CONFIRM (also listed in the chat hand-off)
--   * TDS is a flat 18 percent of gross earnings, deducted from net pay (owner instruction,
--     2026-10-30). Gross includes the wellbeing subsidy. This is NOT the slab computation that
--     salary TDS normally follows, and at these salaries statutory TDS would be nil; it is seeded
--     as one editable row (component_type 'tds') so changing the rate or base later is one UPDATE.
--     statutory_code 'TDS_192' is kept from the existing template rows.
--   * "Uday" is mapped to Udaya Dwibhasyam, the only Udaya in organization 181. The ledger also
--     lists an "Udaya S" who is not in the employee table. Delete that employee block if wrong.
--   * Two payslip files (Uday, Hemant) carry the remark "SAMPLE -- for format review only".
--     They are treated as exact figures because the owner said so.
--   * The wellbeing subsidy is stored as a compensation row ('wellbeing_subsidy') and the payroll
--     generator turns it into an ordinary earning line (type 'allowance', label 'Wellbeing Subsidy')
--     inside gross pay and inside the 18 percent TDS base (owner decision, 2026-10-30; see
--     docs/PAYROLL-BUILD-BRIEF.md section 4). Gross = all earning lines; net = gross - TDS.
--   * No PF, loan or advance rows: none of the payslips shows them. Professional Tax is kept
--     because every payslip prints that line (0.00).
--
-- WHAT THIS FILE CANNOT DO
--   * wfo.fn_wfo_generate_payroll_run (13_payroll_stage2_functions_PROPOSED.sql, rewritten) reads
--     exactly this shape: one earning line per compensation row, deductions from the config rows.
--     The four earning config rows below are 'manual' on purpose, so the generator ignores them and
--     the compensation rows own the amounts (nothing is counted twice).
--   * It creates no employees. Hemant, Teja, Venkat, Tejasri, Karthik and Udaya S are not in
--     wfo.wfo_employee; create them through the canonical path
--     (wfo.fn_provision_employee, see docs/WFO-PERSON-CREATION-PATHS.md) and add their blocks.
--
-- Marker: every row written here starts its description / change_reason with
-- 'seed:15_dts_pvt_payroll_seed' so the rollback removes exactly these rows and no others.
-- Records itself in supabase_migrations.schema_migrations as 20261030150000.

begin;

do $preflight$
declare
  v_missing text[] := array[]::text[];
  v_org record;
  v_bad_employees text[];
begin
  if to_regclass('admin.organization') is null then v_missing := array_append(v_missing, 'admin.organization'); end if;
  if to_regclass('wfo.wfo_employee') is null then v_missing := array_append(v_missing, 'wfo.wfo_employee'); end if;
  if to_regclass('wfo.wfo_employee_compensation') is null then v_missing := array_append(v_missing, 'wfo.wfo_employee_compensation'); end if;
  if to_regclass('wfo.wfo_payroll_component_config') is null then v_missing := array_append(v_missing, 'wfo.wfo_payroll_component_config'); end if;
  if to_regclass('wfo.wfo_payroll_run') is null then v_missing := array_append(v_missing, 'wfo.wfo_payroll_run'); end if;
  if to_regclass('wfo.wfo_payslip') is null then v_missing := array_append(v_missing, 'wfo.wfo_payslip'); end if;
  if to_regclass('supabase_migrations.schema_migrations') is null then v_missing := array_append(v_missing, 'supabase_migrations.schema_migrations'); end if;
  if cardinality(v_missing) > 0 then
    raise exception 'DTS_PVT_PAYROLL_SEED_DRIFT: missing objects: %', array_to_string(v_missing, ', ');
  end if;

  select organization_code, currency_code into v_org from admin.organization where organization_id = 181;
  if not found or v_org.organization_code is distinct from 'DTSPVTLTD' or v_org.currency_code is distinct from 'INR' then
    raise exception 'DTS_PVT_PAYROLL_SEED_DRIFT: organization 181 is not DTSPVTLTD with currency INR (found % / %)',
      v_org.organization_code, v_org.currency_code;
  end if;

  -- Every employee id this file writes to must still be that person, active, in organization 181.
  select array_agg(x.first_name || ' ' || x.last_name order by x.first_name)
  into v_bad_employees
  from (values
    ('e0692de4-effe-4397-bbea-c5d3bfe9fe3a'::uuid, 'Udaya',  'Dwibhasyam'),
    ('6d12dc05-7295-43fa-85e5-f20f5afa51e8'::uuid, 'Poorna', 'Chodavarapu')
  ) x(employee_id, first_name, last_name)
  where not exists (
    select 1 from wfo.wfo_employee e
    where e.employee_id = x.employee_id
      and e.organization_id = 181
      and e.first_name = x.first_name
      and e.last_name = x.last_name
      and e.employment_status = 'active'
  );
  if v_bad_employees is not null then
    raise exception 'DTS_PVT_PAYROLL_SEED_DRIFT: employee not found, renamed or not active in organization 181: %',
      array_to_string(v_bad_employees, ', ');
  end if;

  -- Refuse to double-apply, and refuse to seed over real payroll activity.
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261030150000') then
    raise exception 'DTS_PVT_PAYROLL_SEED_ALREADY_APPLIED: ledger row 20261030150000 exists.';
  end if;
  if exists (select 1 from wfo.wfo_payroll_component_config where organization_id = 181) then
    raise exception 'DTS_PVT_PAYROLL_SEED_ALREADY_APPLIED: organization 181 already has payroll component rows.';
  end if;
  if exists (select 1 from wfo.wfo_employee_compensation where organization_id = 181) then
    raise exception 'DTS_PVT_PAYROLL_SEED_ALREADY_APPLIED: organization 181 already has compensation rows.';
  end if;
  if exists (select 1 from wfo.wfo_payroll_run where organization_id = 181)
     or exists (select 1 from wfo.wfo_payslip where organization_id = 181) then
    raise exception 'DTS_PVT_PAYROLL_SEED_DRIFT: organization 181 already has payroll runs or payslips.';
  end if;
end
$preflight$;

-- 1. Components. component_type stays inside the vocabulary the payslip line tables accept
--    (earning: basic/hra/allowance/other; deduction: pt/tds) so a generated payslip cannot
--    trip those CHECK constraints. Earnings are 'manual': the amount is the employee's own
--    compensation row (compensation_type in the description of each row).
insert into wfo.wfo_payroll_component_config
  (organization_id, component_category, component_type, component_label, description,
   calculation_method, percentage, fixed_amount, borne_by, is_statutory, statutory_code,
   effective_from, is_active, display_order)
values
  (181, 'earning',   'basic',     'Basic Salary',
     'seed:15_dts_pvt_payroll_seed | amount = employee compensation row type basic',
     'manual', null, null, 'employee', false, null,       date '2026-04-01', true, 1),
  (181, 'earning',   'hra',       'House Rent Allowances',
     'seed:15_dts_pvt_payroll_seed | amount = employee compensation row type hra',
     'manual', null, null, 'employee', false, null,       date '2026-04-01', true, 2),
  (181, 'earning',   'allowance', 'Transport Allowance',
     'seed:15_dts_pvt_payroll_seed | amount = employee compensation row type transport_allowance',
     'manual', null, null, 'employee', false, null,       date '2026-04-01', true, 3),
  (181, 'earning',   'other',     'Other Allowances',
     'seed:15_dts_pvt_payroll_seed | amount = employee compensation row type other_allowance',
     'manual', null, null, 'employee', false, null,       date '2026-04-01', true, 4),
  (181, 'deduction', 'pt',        'Professional Tax',
     'seed:15_dts_pvt_payroll_seed | printed on every DTS payslip; 0.00 today; Telangana slab pending',
     'slab',   null, null, 'employee', true,  'PT',       date '2026-04-01', true, 1),
  (181, 'deduction', 'tds',       'Tax Deducted at Source',
     'seed:15_dts_pvt_payroll_seed | owner-set flat 18 percent of gross earnings (including wellbeing subsidy); not a Section 392 slab computation',
     'percentage_of_gross', 18, null, 'employee', true, 'TDS_192', date '2026-04-01', true, 2);

-- 2. Pay structure per employee, INR, one row per payslip component. Open-ended (effective_to null).
insert into wfo.wfo_employee_compensation
  (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason, status)
select 181, v.employee_id, v.compensation_type, v.amount, 'INR', v.effective_from, v.change_reason, true
from (values
  -- Udaya Dwibhasyam <- "Uday", August 2026 payslip (mapping assumed, see header)
  ('e0692de4-effe-4397-bbea-c5d3bfe9fe3a'::uuid, 'basic',               5000::numeric, date '2026-08-01',
     'seed:15_dts_pvt_payroll_seed | DTS_Payslip_Uday_August_2026_SAMPLE.pdf'),
  ('e0692de4-effe-4397-bbea-c5d3bfe9fe3a'::uuid, 'hra',                 2000::numeric, date '2026-08-01',
     'seed:15_dts_pvt_payroll_seed | DTS_Payslip_Uday_August_2026_SAMPLE.pdf'),
  ('e0692de4-effe-4397-bbea-c5d3bfe9fe3a'::uuid, 'transport_allowance', 6000::numeric, date '2026-08-01',
     'seed:15_dts_pvt_payroll_seed | DTS_Payslip_Uday_August_2026_SAMPLE.pdf'),
  ('e0692de4-effe-4397-bbea-c5d3bfe9fe3a'::uuid, 'wellbeing_subsidy',   5000::numeric, date '2026-08-01',
     'seed:15_dts_pvt_payroll_seed | DTS_Payslip_Uday_August_2026_SAMPLE.pdf | ordinary earning inside gross (Wellbeing Subsidy)'),
  -- Poorna Chodavarapu <- "Poorna Sowghandhika", April 2026 payslip (latest slip provided)
  ('6d12dc05-7295-43fa-85e5-f20f5afa51e8'::uuid, 'basic',               5000::numeric, date '2026-04-01',
     'seed:15_dts_pvt_payroll_seed | Salary_slip_Poorna_S.pdf'),
  ('6d12dc05-7295-43fa-85e5-f20f5afa51e8'::uuid, 'hra',                 2000::numeric, date '2026-04-01',
     'seed:15_dts_pvt_payroll_seed | Salary_slip_Poorna_S.pdf'),
  ('6d12dc05-7295-43fa-85e5-f20f5afa51e8'::uuid, 'other_allowance',     3000::numeric, date '2026-04-01',
     'seed:15_dts_pvt_payroll_seed | Salary_slip_Poorna_S.pdf')
) v(employee_id, compensation_type, amount, effective_from, change_reason);

-- TO ADD once the owner confirms INR monthly figures (ledger numbers are not salaries, see header).
-- Same pattern, one row per component. These employees ARE in organization 181:
--   3931f36d-5cbb-466a-ab91-71589f27124d  Manaswini Kosuru   (EMP-000002)  ledger "Manaswini K"
--   ddadc793-37cc-43a2-a843-824c6734bf11  Nikhil Sanga       (EMP-000008)  ledger "Nikhil Sanga"
--   364a02e4-cfbe-41f3-ac6e-56df947022e1  Siri Ramidi        (EMP-000005)  ledger "Siri r"
-- Also add each id to the preflight list above, and raise the counts in the postcheck.

do $postcheck$
declare
  v_cfg int;
  v_tds int;
  v_comp int;
  v_gross_udaya numeric;
  v_gross_poorna numeric;
begin
  select count(*) into v_cfg from wfo.wfo_payroll_component_config
  where organization_id = 181 and starts_with(description, 'seed:15_dts_pvt_payroll_seed');
  if v_cfg <> 6 then
    raise exception 'Postcondition failed: expected 6 component rows for organization 181, found %.', v_cfg;
  end if;

  select count(*) into v_tds from wfo.wfo_payroll_component_config
  where organization_id = 181 and component_type = 'tds' and calculation_method = 'percentage_of_gross'
    and percentage = 18 and is_active and effective_to is null;
  if v_tds <> 1 then
    raise exception 'Postcondition failed: expected exactly one active 18 percent TDS row, found %.', v_tds;
  end if;

  select count(*) into v_comp from wfo.wfo_employee_compensation
  where organization_id = 181 and starts_with(change_reason, 'seed:15_dts_pvt_payroll_seed');
  if v_comp <> 7 then
    raise exception 'Postcondition failed: expected 7 compensation rows for organization 181, found %.', v_comp;
  end if;

  if exists (select 1 from wfo.wfo_employee_compensation
             where organization_id = 181 and starts_with(change_reason, 'seed:15_dts_pvt_payroll_seed')
               and currency_code <> 'INR') then
    raise exception 'Postcondition failed: a seeded compensation row is not in INR.';
  end if;

  select coalesce(sum(amount), 0) into v_gross_udaya from wfo.wfo_employee_compensation
  where organization_id = 181 and employee_id = 'e0692de4-effe-4397-bbea-c5d3bfe9fe3a'
    and compensation_type in ('basic', 'hra', 'transport_allowance', 'other_allowance', 'wellbeing_subsidy');
  if v_gross_udaya <> 18000 then
    raise exception 'Postcondition failed: Udaya gross should be 18000 (including the wellbeing subsidy), found %.', v_gross_udaya;
  end if;

  select coalesce(sum(amount), 0) into v_gross_poorna from wfo.wfo_employee_compensation
  where organization_id = 181 and employee_id = '6d12dc05-7295-43fa-85e5-f20f5afa51e8'
    and compensation_type in ('basic', 'hra', 'transport_allowance', 'other_allowance', 'wellbeing_subsidy');
  if v_gross_poorna <> 10000 then
    raise exception 'Postcondition failed: Poorna gross should be 10000 (April payslip), found %.', v_gross_poorna;
  end if;
end
$postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name)
values ('20261030150000', 'dts_pvt_payroll_seed');

commit;

-- Read-only verify: run supabase/ats-adoption/15_dts_pvt_payroll_seed_VERIFY.sql
